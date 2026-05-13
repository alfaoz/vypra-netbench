-- Vypra Netbench: raw modem latency and throughput tester for CC:Tweaked.
-- Run on two computers with wireless/ender modems attached.

local VERSION = "0.1.0"
local DEFAULT_CHANNEL = 55001
local DEFAULT_PINGS = 40
local DEFAULT_SECONDS = 5
local DEFAULT_PAYLOAD = 512
local DEFAULT_RATE = 20
local PROTO = "vypra-netbench"

local args = { ... }

local function usage()
  print("Vypra Netbench " .. VERSION)
  print("Usage:")
  print("  vnb server [channel]")
  print("  vnb client [channel] [pings] [seconds] [payloadBytes] [rateHz]")
  print("")
  print("Examples:")
  print("  vnb server 55001")
  print("  vnb client 55001 60 8 512 20")
  print("  vnb client 55001 60 8 512 0   -- blast/max throughput")
end

local function die(message)
  printError(message)
  return error(message, 0)
end

local function now_ms()
  return os.epoch("utc")
end

local function now_s()
  return os.clock()
end

local function parse_num(value, default, name, min_value, max_value)
  if value == nil or value == "" then return default end
  local n = tonumber(value)
  if not n then die(name .. " must be a number") end
  if min_value and n < min_value then die(name .. " must be >= " .. tostring(min_value)) end
  if max_value and n > max_value then die(name .. " must be <= " .. tostring(max_value)) end
  return n
end

local function find_modem()
  local modem = peripheral.find("modem")
  if not modem then die("No modem attached") end
  if not modem.isWireless or not modem.isWireless() then
    print("Warning: modem is not wireless. This still works for wired modem tests.")
  end
  return modem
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
          local matched = matcher(message, reply_channel, distance)
          if matched then
            os.cancelTimer(timer)
            return message, reply_channel, distance
          end
        end
      end
    end
  end
end

local function percentile(values, p)
  if #values == 0 then return 0 end
  table.sort(values)
  local index = math.ceil(#values * p)
  if index < 1 then index = 1 end
  if index > #values then index = #values end
  return values[index]
end

local function average(values)
  if #values == 0 then return 0 end
  local total = 0
  for i = 1, #values do total = total + values[i] end
  return total / #values
end

local function make_payload(size)
  if size <= 0 then return "" end
  local chunk = "0123456789abcdef"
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

local function run_server(channel)
  local modem = find_modem()
  modem.open(channel)

  print("Vypra Netbench server " .. VERSION)
  print("Computer ID: " .. os.getComputerID())
  print("Listening on modem channel " .. channel)
  print("Press Ctrl+T to stop.")

  local streams = {}

  while true do
    local event, side, recv_channel, reply_channel, message, distance = os.pullEvent("modem_message")
    if recv_channel == channel and type(message) == "table" and message.proto == PROTO then
      if message.type == "hello" then
        modem.transmit(reply_channel, channel, {
          proto = PROTO,
          type = "hello_ack",
          version = VERSION,
          server_id = os.getComputerID(),
          server_time_ms = now_ms(),
          client_id = message.client_id,
        })
      elseif message.type == "ping" then
        modem.transmit(reply_channel, channel, {
          proto = PROTO,
          type = "pong",
          seq = message.seq,
          client_send_ms = message.client_send_ms,
          server_recv_ms = now_ms(),
          server_id = os.getComputerID(),
          client_id = message.client_id,
        })
      elseif message.type == "stream_start" then
        streams[message.stream_id] = {
          first_ms = nil,
          last_ms = nil,
          packets = 0,
          bytes = 0,
          min_seq = nil,
          max_seq = nil,
        }
        modem.transmit(reply_channel, channel, {
          proto = PROTO,
          type = "stream_ready",
          stream_id = message.stream_id,
          server_time_ms = now_ms(),
        })
      elseif message.type == "stream_data" then
        local stream = streams[message.stream_id]
        if stream then
          local t = now_ms()
          stream.first_ms = stream.first_ms or t
          stream.last_ms = t
          stream.packets = stream.packets + 1
          stream.bytes = stream.bytes + #(message.payload or "")
          stream.min_seq = stream.min_seq and math.min(stream.min_seq, message.seq) or message.seq
          stream.max_seq = stream.max_seq and math.max(stream.max_seq, message.seq) or message.seq
        end
      elseif message.type == "stream_done" then
        local stream = streams[message.stream_id] or {
          packets = 0,
          bytes = 0,
          first_ms = now_ms(),
          last_ms = now_ms(),
        }
        local span_s = 0
        if stream.first_ms and stream.last_ms and stream.last_ms >= stream.first_ms then
          span_s = math.max((stream.last_ms - stream.first_ms) / 1000, 0)
        end
        local expected = tonumber(message.sent_packets) or 0
        local lost = expected - stream.packets
        if lost < 0 then lost = 0 end
        modem.transmit(reply_channel, channel, {
          proto = PROTO,
          type = "stream_report",
          stream_id = message.stream_id,
          sent_packets = expected,
          received_packets = stream.packets,
          lost_packets = lost,
          bytes = stream.bytes,
          receive_span_s = span_s,
          server_time_ms = now_ms(),
        })
        streams[message.stream_id] = nil
      end
    end
  end
end

local function run_client(channel, pings, seconds, payload_size, rate_hz)
  local modem = find_modem()
  local reply_channel = channel + 1
  if reply_channel > 65535 then reply_channel = channel - 1 end
  if reply_channel < 0 then die("Invalid reply channel") end

  modem.open(reply_channel)

  local client_id = os.getComputerID()
  print("Vypra Netbench client " .. VERSION)
  print("Computer ID: " .. client_id)
  print("Target channel: " .. channel)
  print("Reply channel:  " .. reply_channel)

  modem.transmit(channel, reply_channel, {
    proto = PROTO,
    type = "hello",
    client_id = client_id,
    client_time_ms = now_ms(),
  })

  local hello = listen_until(modem, reply_channel, 3, function(message)
    return message.type == "hello_ack" and message.client_id == client_id
  end)
  if not hello then die("No server reply. Is the server running on channel " .. channel .. "?") end

  print("Server ID: " .. tostring(hello.server_id))
  print("")
  print("Ping test: " .. pings .. " packets")

  local rtts = {}
  local one_ways = {}
  local lost = 0

  for seq = 1, pings do
    local send_clock = now_s()
    local send_ms = now_ms()
    modem.transmit(channel, reply_channel, {
      proto = PROTO,
      type = "ping",
      seq = seq,
      client_id = client_id,
      client_send_ms = send_ms,
    })

    local pong = listen_until(modem, reply_channel, 1.5, function(message)
      return message.type == "pong" and message.seq == seq and message.client_id == client_id
    end)

    if pong then
      local recv_clock = now_s()
      local rtt_ms = (recv_clock - send_clock) * 1000
      rtts[#rtts + 1] = rtt_ms

      if pong.server_recv_ms and pong.client_send_ms then
        one_ways[#one_ways + 1] = pong.server_recv_ms - pong.client_send_ms
      end
    else
      lost = lost + 1
    end

    sleep(0)
  end

  print("Received: " .. #rtts .. "/" .. pings .. "  Lost: " .. lost)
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

  print("")
  local rate_label = rate_hz == 0 and "blast" or (tostring(rate_hz) .. " Hz")
  print("Throughput test: " .. seconds .. "s, payload " .. payload_size .. " B, rate " .. rate_label)

  local stream_id = tostring(client_id) .. "-" .. tostring(now_ms())
  modem.transmit(channel, reply_channel, {
    proto = PROTO,
    type = "stream_start",
    stream_id = stream_id,
    client_id = client_id,
  })

  local ready = listen_until(modem, reply_channel, 3, function(message)
    return message.type == "stream_ready" and message.stream_id == stream_id
  end)
  if not ready then die("Server did not accept throughput stream") end

  local payload = make_payload(payload_size)
  local interval = rate_hz > 0 and (1 / rate_hz) or 0
  local started = now_s()
  local deadline = started + seconds
  local seq = 0
  local sent_bytes = 0
  local next_send = started

  while now_s() < deadline do
    local t = now_s()
    if rate_hz == 0 or t >= next_send then
      seq = seq + 1
      modem.transmit(channel, reply_channel, {
        proto = PROTO,
        type = "stream_data",
        stream_id = stream_id,
        seq = seq,
        payload = payload,
      })
      sent_bytes = sent_bytes + payload_size
      if rate_hz > 0 then
        next_send = next_send + interval
      elseif seq % 64 == 0 then
        sleep(0)
      end
    else
      sleep(math.min(next_send - t, 0.05))
    end
  end

  modem.transmit(channel, reply_channel, {
    proto = PROTO,
    type = "stream_done",
    stream_id = stream_id,
    sent_packets = seq,
    sent_bytes = sent_bytes,
    client_done_ms = now_ms(),
  })

  local report = listen_until(modem, reply_channel, 5, function(message)
    return message.type == "stream_report" and message.stream_id == stream_id
  end)

  if not report then
    printError("No throughput report received")
    return
  end

  local span = report.receive_span_s or seconds
  print("Sent packets:     " .. seq)
  print("Received packets: " .. tostring(report.received_packets))
  print("Lost packets:     " .. tostring(report.lost_packets))
  print("Sent payload:     " .. sent_bytes .. " B (" .. fmt_rate(sent_bytes, seconds) .. ")")
  print("Received payload: " .. tostring(report.bytes) .. " B (" .. fmt_rate(report.bytes or 0, span) .. ")")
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
  local payload = parse_num(args[5], DEFAULT_PAYLOAD, "payloadBytes", 0, 65535)
  local rate = parse_num(args[6], DEFAULT_RATE, "rateHz", 0, 200)
  run_client(channel, pings, seconds, payload, rate)
else
  usage()
  die("Unknown mode: " .. tostring(mode))
end
