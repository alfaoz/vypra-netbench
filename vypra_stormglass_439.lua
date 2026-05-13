-- Vypra Stormglass 439: raw modem latency/stress tester for CC:Tweaked.
-- Run on two computers with wireless/ender modems attached.

local VERSION = "0.2.0"
local PROTO = "vypra-stormglass-439"

local DEFAULT_CHANNEL = 55001
local DEFAULT_PINGS = 80
local DEFAULT_SECONDS = 8
local DEFAULT_PAYLOAD = 512
local DEFAULT_RATE = 20
local DEFAULT_LANES = 1
local MAX_LANES = 64

local args = { ... }

local function usage()
  print("Vypra Stormglass 439 " .. VERSION)
  print("")
  print("Usage:")
  print("  vnb server [channel]")
  print("  vnb client [channel] [pings] [seconds] [payloadBytes] [rateHz] [lanes] [duplex]")
  print("")
  print("Examples:")
  print("  vnb server 55001")
  print("  vnb client 55001 80 8 512 20 1")
  print("  vnb client 55001 100 10 4096 0 8 duplex")
  print("  vnb client 55001 120 15 16384 0 16 duplex")
  print("")
  print("rateHz 0 = blast as fast as possible.")
  print("duplex true/yes/duplex/both = send both directions during stress.")
end

local function die(message)
  printError(message)
  return error(message, 0)
end

local function now_ms()
  return os.epoch("utc")
end

local function now_s()
  return os.epoch("utc") / 1000
end

local function parse_num(value, default, name, min_value, max_value)
  if value == nil or value == "" then return default end
  local n = tonumber(value)
  if not n then die(name .. " must be a number") end
  if min_value and n < min_value then die(name .. " must be >= " .. tostring(min_value)) end
  if max_value and n > max_value then die(name .. " must be <= " .. tostring(max_value)) end
  return n
end

local function parse_bool(value)
  if value == nil then return false end
  value = string.lower(tostring(value))
  return value == "1" or value == "true" or value == "yes" or value == "y"
    or value == "duplex" or value == "both"
end

local function assert_channel_range(base, lanes, label)
  if base < 0 or base > 65535 then die(label .. " channel must be 0-65535") end
  if base + lanes - 1 > 65535 then
    die(label .. " channel range exceeds 65535")
  end
end

local function choose_reply_base(channel, lanes)
  local candidate = channel + 1000
  if candidate + lanes - 1 <= 65535 then return candidate end

  candidate = channel - 1000 - lanes
  if candidate >= 0 then return candidate end

  die("Could not choose a safe reply channel range for this base channel")
end

local function find_modem()
  local modem = peripheral.find("modem")
  if not modem then die("No modem attached") end
  if not modem.isWireless or not modem.isWireless() then
    print("Warning: modem is not wireless. This still works for wired modem tests.")
  end
  return modem
end

local function open_range(modem, base, lanes)
  for i = 0, lanes - 1 do
    modem.open(base + i)
  end
end

local function close_extra_range(modem, base, lanes)
  for i = 1, lanes - 1 do
    if modem.isOpen and modem.isOpen(base + i) then
      modem.close(base + i)
    end
  end
end

local function listen_until(modem, channel, timeout_s, matcher)
  local deadline = now_s() + timeout_s
  while true do
    local remaining = deadline - now_s()
    if remaining <= 0 then return nil end

    local timer = os.startTimer(remaining)
    while true do
      local event = { os.pullEvent() }
      if event[1] == "timer" and event[2] == timer then
        return nil
      elseif event[1] == "modem_message" then
        local recv_channel = event[3]
        local reply_channel = event[4]
        local message = event[5]
        local distance = event[6]
        if recv_channel == channel and type(message) == "table" and message.proto == PROTO then
          if matcher(message, reply_channel, distance) then
            os.cancelTimer(timer)
            return message, reply_channel, distance
          end
        end
      end
    end
  end
end

local function average(values)
  if #values == 0 then return 0 end
  local total = 0
  for i = 1, #values do total = total + values[i] end
  return total / #values
end

local function percentile(values, p)
  if #values == 0 then return 0 end
  table.sort(values)
  local index = math.ceil(#values * p)
  if index < 1 then index = 1 end
  if index > #values then index = #values end
  return values[index]
end

local function make_payload(size)
  if size <= 0 then return "" end
  local chunk = "0123456789abcdef0123456789abcdef"
  local pieces = {}
  local remaining = size
  while remaining > 0 do
    local part = chunk
    if remaining < #chunk then part = string.sub(chunk, 1, remaining) end
    pieces[#pieces + 1] = part
    remaining = remaining - #part
  end
  return table.concat(pieces)
end

local function fmt_ms(value)
  if value <= 0 then return "<1 ms" end
  return string.format("%.2f ms", value)
end

local function fmt_rate(bytes, seconds)
  if seconds <= 0 then return "n/a" end
  local bps = bytes / seconds
  if bps >= 1024 * 1024 then
    return string.format("%.2f MiB/s", bps / 1024 / 1024)
  elseif bps >= 1024 then
    return string.format("%.2f KiB/s", bps / 1024)
  else
    return string.format("%.0f B/s", bps)
  end
end

local function note_receive(counter, payload)
  local t = now_ms()
  counter.first_ms = counter.first_ms or t
  counter.last_ms = t
  counter.packets = counter.packets + 1
  counter.bytes = counter.bytes + #(payload or "")
end

local function new_counter()
  return {
    packets = 0,
    bytes = 0,
    first_ms = nil,
    last_ms = nil,
  }
end

local function counter_span_s(counter, fallback)
  if counter.first_ms and counter.last_ms and counter.last_ms >= counter.first_ms then
    local span = (counter.last_ms - counter.first_ms) / 1000
    if span > 0 then return span end
  end
  return fallback
end

local function safe_transmit(modem, channel, reply_channel, message)
  local ok, err = pcall(function()
    modem.transmit(channel, reply_channel, message)
  end)
  return ok, err
end

local function run_server(channel)
  local modem = find_modem()
  modem.open(channel)

  local streams = {}

  local function send_down(stream)
    local lane = stream.down_seq % stream.lanes
    local ok = safe_transmit(modem, stream.reply_base + lane, stream.target_base + lane, {
      proto = PROTO,
      type = "stream_down",
      stream_id = stream.id,
      seq = stream.down_seq + 1,
      lane = lane,
      payload = stream.down_payload,
    })
    if ok then
      stream.down_seq = stream.down_seq + 1
      stream.down_bytes = stream.down_bytes + stream.payload_size
    else
      stream.down_errors = stream.down_errors + 1
    end
  end

  local function receive_loop()
    while true do
      local event, side, recv_channel, reply_channel, message, distance = os.pullEvent("modem_message")
      if type(message) == "table" and message.proto == PROTO then
        if message.type == "hello" and recv_channel == channel then
          safe_transmit(modem, reply_channel, channel, {
            proto = PROTO,
            type = "hello_ack",
            version = VERSION,
            server_id = os.getComputerID(),
            server_time_ms = now_ms(),
            client_id = message.client_id,
          })
        elseif message.type == "ping" and recv_channel == channel then
          safe_transmit(modem, reply_channel, channel, {
            proto = PROTO,
            type = "pong",
            seq = message.seq,
            client_send_ms = message.client_send_ms,
            server_recv_ms = now_ms(),
            server_id = os.getComputerID(),
            client_id = message.client_id,
          })
        elseif message.type == "stream_start" and recv_channel == channel then
          local lanes = tonumber(message.lanes) or 1
          local target_base = tonumber(message.target_base) or channel
          local reply_base = tonumber(message.reply_base) or reply_channel
          assert_channel_range(target_base, lanes, "target")
          assert_channel_range(reply_base, lanes, "reply")
          open_range(modem, target_base, lanes)

          local stream = {
            id = message.stream_id,
            client_id = message.client_id,
            target_base = target_base,
            reply_base = reply_base,
            lanes = lanes,
            started_s = now_s(),
            deadline_s = now_s() + (tonumber(message.seconds) or DEFAULT_SECONDS),
            rate_hz = tonumber(message.rate_hz) or DEFAULT_RATE,
            payload_size = tonumber(message.payload_size) or DEFAULT_PAYLOAD,
            duplex = message.duplex == true,
            upload = new_counter(),
            down_payload = make_payload(tonumber(message.payload_size) or DEFAULT_PAYLOAD),
            down_seq = 0,
            down_bytes = 0,
            down_errors = 0,
            next_down_s = now_s(),
          }
          streams[stream.id] = stream

          safe_transmit(modem, reply_base, target_base, {
            proto = PROTO,
            type = "stream_ready",
            stream_id = stream.id,
            server_time_ms = now_ms(),
          })
        elseif message.type == "stream_data" then
          local stream = streams[message.stream_id]
          if stream then
            note_receive(stream.upload, message.payload)
          end
        elseif message.type == "stream_done" and recv_channel == channel then
          local stream = streams[message.stream_id]
          if stream then
            local expected = tonumber(message.sent_packets) or 0
            local lost = expected - stream.upload.packets
            if lost < 0 then lost = 0 end
            safe_transmit(modem, stream.reply_base, stream.target_base, {
              proto = PROTO,
              type = "stream_report",
              stream_id = stream.id,
              sent_packets = expected,
              received_packets = stream.upload.packets,
              lost_packets = lost,
              upload_bytes = stream.upload.bytes,
              upload_span_s = counter_span_s(stream.upload, tonumber(message.seconds) or DEFAULT_SECONDS),
              down_sent_packets = stream.down_seq,
              down_sent_bytes = stream.down_bytes,
              down_send_errors = stream.down_errors,
              server_time_ms = now_ms(),
            })
            close_extra_range(modem, stream.target_base, stream.lanes)
            streams[stream.id] = nil
          end
        end
      end
    end
  end

  local function duplex_loop()
    while true do
      local did_work = false
      local t = now_s()

      for _, stream in pairs(streams) do
        if stream.duplex and t < stream.deadline_s then
          if stream.rate_hz == 0 then
            local burst = math.max(16, stream.lanes * 8)
            for _ = 1, burst do
              send_down(stream)
            end
            did_work = true
          else
            local interval = 1 / stream.rate_hz
            local guard = 0
            while stream.next_down_s <= t and guard < 128 do
              send_down(stream)
              stream.next_down_s = stream.next_down_s + interval
              guard = guard + 1
              did_work = true
            end
          end
        end
      end

      if did_work then
        sleep(0)
      else
        sleep(0.02)
      end
    end
  end

  print("Vypra Stormglass 439 server " .. VERSION)
  print("Computer ID: " .. os.getComputerID())
  print("Listening on channel " .. channel)
  print("Opens extra lane channels during stress tests.")
  print("Press Ctrl+T to stop.")

  parallel.waitForAny(receive_loop, duplex_loop)
end

local function print_latency_results(rtts, one_ways, sent, lost)
  print("Received: " .. #rtts .. "/" .. sent .. "  Lost: " .. lost)
  if #rtts > 0 then
    print("RTT avg: " .. fmt_ms(average(rtts)))
    print("RTT p50: " .. fmt_ms(percentile(rtts, 0.50)))
    print("RTT p95: " .. fmt_ms(percentile(rtts, 0.95)))
    print("RTT max: " .. fmt_ms(percentile(rtts, 1.00)))
  end
  if #one_ways > 0 then
    print("One-way approx avg: " .. fmt_ms(average(one_ways)))
    print("One-way approx p95: " .. fmt_ms(percentile(one_ways, 0.95)))
    print("Note: one-way uses os.epoch(\"utc\") on both computers.")
  end
end

local function wait_report_counting_down(reply_base, lanes, stream_id, down, timeout_s)
  local deadline = now_s() + timeout_s
  while true do
    local remaining = deadline - now_s()
    if remaining <= 0 then return nil end

    local timer = os.startTimer(remaining)
    while true do
      local event = { os.pullEvent() }
      if event[1] == "timer" and event[2] == timer then
        return nil
      elseif event[1] == "modem_message" then
        local recv_channel = event[3]
        local message = event[5]
        if recv_channel >= reply_base and recv_channel <= reply_base + lanes - 1
          and type(message) == "table" and message.proto == PROTO then
          if message.type == "stream_down" and message.stream_id == stream_id then
            note_receive(down, message.payload)
          elseif message.type == "stream_report" and message.stream_id == stream_id then
            os.cancelTimer(timer)
            return message
          end
        end
      end
    end
  end
end

local function run_client(channel, pings, seconds, payload_size, rate_hz, lanes, duplex)
  local modem = find_modem()
  local reply_base = choose_reply_base(channel, lanes)

  assert_channel_range(channel, lanes, "target")
  assert_channel_range(reply_base, lanes, "reply")
  open_range(modem, reply_base, lanes)

  local client_id = os.getComputerID()
  print("Vypra Stormglass 439 client " .. VERSION)
  print("Computer ID: " .. client_id)
  print("Target channel range: " .. channel .. "-" .. (channel + lanes - 1))
  print("Reply channel range:  " .. reply_base .. "-" .. (reply_base + lanes - 1))

  safe_transmit(modem, channel, reply_base, {
    proto = PROTO,
    type = "hello",
    client_id = client_id,
    client_time_ms = now_ms(),
  })

  local hello = listen_until(modem, reply_base, 3, function(message)
    return message.type == "hello_ack" and message.client_id == client_id
  end)
  if not hello then die("No server reply. Is the server running on channel " .. channel .. "?") end

  print("Server ID: " .. tostring(hello.server_id))
  print("")
  print("Ping test: " .. pings .. " sequential packets")

  local rtts = {}
  local one_ways = {}
  local lost = 0

  for seq = 1, pings do
    local send_ms = now_ms()
    safe_transmit(modem, channel, reply_base, {
      proto = PROTO,
      type = "ping",
      seq = seq,
      client_id = client_id,
      client_send_ms = send_ms,
    })

    local pong = listen_until(modem, reply_base, 1.5, function(message)
      return message.type == "pong" and message.seq == seq and message.client_id == client_id
    end)

    if pong then
      local recv_ms = now_ms()
      rtts[#rtts + 1] = recv_ms - send_ms

      if pong.server_recv_ms and pong.client_send_ms then
        one_ways[#one_ways + 1] = pong.server_recv_ms - pong.client_send_ms
      end
    else
      lost = lost + 1
    end

    sleep(0)
  end

  print_latency_results(rtts, one_ways, pings, lost)

  local stream_id = tostring(client_id) .. "-" .. tostring(now_ms())
  local rate_label = rate_hz == 0 and "blast" or (tostring(rate_hz) .. " Hz")
  print("")
  print("Stress test:")
  print("  duration: " .. seconds .. "s")
  print("  payload:  " .. payload_size .. " B")
  print("  rate:     " .. rate_label)
  print("  lanes:    " .. lanes)
  print("  duplex:   " .. tostring(duplex))

  safe_transmit(modem, channel, reply_base, {
    proto = PROTO,
    type = "stream_start",
    stream_id = stream_id,
    client_id = client_id,
    target_base = channel,
    reply_base = reply_base,
    lanes = lanes,
    seconds = seconds,
    payload_size = payload_size,
    rate_hz = rate_hz,
    duplex = duplex,
  })

  local ready = listen_until(modem, reply_base, 3, function(message)
    return message.type == "stream_ready" and message.stream_id == stream_id
  end)
  if not ready then die("Server did not accept stress stream") end

  local payload = make_payload(payload_size)
  local interval = rate_hz > 0 and (1 / rate_hz) or 0
  local started = now_s()
  local deadline = started + seconds
  local next_send = started
  local sent_packets = 0
  local sent_bytes = 0
  local send_errors = 0
  local down = new_counter()

  local function send_one()
    local lane = sent_packets % lanes
    local ok = safe_transmit(modem, channel + lane, reply_base + lane, {
      proto = PROTO,
      type = "stream_data",
      stream_id = stream_id,
      seq = sent_packets + 1,
      lane = lane,
      payload = payload,
    })
    if ok then
      sent_packets = sent_packets + 1
      sent_bytes = sent_bytes + payload_size
    else
      send_errors = send_errors + 1
    end
  end

  local function sender()
    while now_s() < deadline do
      local t = now_s()
      if rate_hz == 0 then
        for _ = 1, math.max(16, lanes * 8) do
          send_one()
        end
        sleep(0)
      elseif t >= next_send then
        local guard = 0
        while next_send <= t and guard < 128 do
          send_one()
          next_send = next_send + interval
          guard = guard + 1
        end
        sleep(0)
      else
        sleep(math.min(next_send - t, 0.05))
      end
    end
  end

  local function receiver()
    if not duplex then return end
    local stop_s = deadline + 1
    while now_s() < stop_s do
      local timer = os.startTimer(math.min(0.2, math.max(0.01, stop_s - now_s())))
      local event = { os.pullEvent() }
      if event[1] == "timer" and event[2] == timer then
        -- keep looping until stop_s
      elseif event[1] == "modem_message" then
        os.cancelTimer(timer)
        local recv_channel = event[3]
        local message = event[5]
        if recv_channel >= reply_base and recv_channel <= reply_base + lanes - 1
          and type(message) == "table" and message.proto == PROTO
          and message.type == "stream_down" and message.stream_id == stream_id then
          note_receive(down, message.payload)
        end
      end
    end
  end

  if duplex then
    parallel.waitForAll(sender, receiver)
  else
    sender()
  end

  safe_transmit(modem, channel, reply_base, {
    proto = PROTO,
    type = "stream_done",
    stream_id = stream_id,
    sent_packets = sent_packets,
    sent_bytes = sent_bytes,
    seconds = seconds,
    client_done_ms = now_ms(),
  })

  local report = wait_report_counting_down(reply_base, lanes, stream_id, down, 5)
  if not report then
    printError("No stress report received")
    return
  end

  local upload_span = report.upload_span_s or seconds
  local upload_lost = report.lost_packets or 0
  local down_span = counter_span_s(down, seconds)
  local down_sent = report.down_sent_packets or 0
  local down_lost = down_sent - down.packets
  if down_lost < 0 then down_lost = 0 end

  print("")
  print("Upload/client -> server:")
  print("  Sent packets:     " .. sent_packets)
  print("  Received packets: " .. tostring(report.received_packets))
  print("  Lost packets:     " .. tostring(upload_lost))
  print("  Send errors:      " .. send_errors)
  print("  Sent payload:     " .. sent_bytes .. " B (" .. fmt_rate(sent_bytes, seconds) .. ")")
  print("  Received payload: " .. tostring(report.upload_bytes) .. " B (" .. fmt_rate(report.upload_bytes or 0, upload_span) .. ")")

  if duplex then
    print("")
    print("Download/server -> client:")
    print("  Sent packets:     " .. tostring(down_sent))
    print("  Received packets: " .. down.packets)
    print("  Lost packets:     " .. tostring(down_lost))
    print("  Server errors:    " .. tostring(report.down_send_errors or 0))
    print("  Sent payload:     " .. tostring(report.down_sent_bytes or 0) .. " B")
    print("  Received payload: " .. down.bytes .. " B (" .. fmt_rate(down.bytes, down_span) .. ")")
  end
end

local mode = args[1]
if mode == nil or mode == "help" or mode == "--help" or mode == "-h" then
  usage()
elseif mode == "server" then
  local channel = parse_num(args[2], DEFAULT_CHANNEL, "channel", 0, 65535)
  run_server(channel)
elseif mode == "client" then
  local channel = parse_num(args[2], DEFAULT_CHANNEL, "channel", 0, 65535)
  local pings = parse_num(args[3], DEFAULT_PINGS, "pings", 1, 10000)
  local seconds = parse_num(args[4], DEFAULT_SECONDS, "seconds", 1, 3600)
  local payload = parse_num(args[5], DEFAULT_PAYLOAD, "payloadBytes", 0, 1048576)
  local rate = parse_num(args[6], DEFAULT_RATE, "rateHz", 0, 10000)
  local lanes = math.floor(parse_num(args[7], DEFAULT_LANES, "lanes", 1, MAX_LANES))
  local duplex = parse_bool(args[8])
  run_client(channel, pings, seconds, payload, rate, lanes, duplex)
else
  usage()
  die("Unknown mode: " .. tostring(mode))
end
