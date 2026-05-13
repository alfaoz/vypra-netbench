# Vypra Netbench

Raw modem latency and throughput tester for CC:Tweaked wireless or ender modems.

This uses `modem.transmit`/`modem_message` directly instead of `rednet`, so it is a closer test for the low-latency Vypra S1 control path.

## Install

```lua
wget https://raw.githubusercontent.com/alfaoz/vypra-netbench/main/vypra_netbench.lua vnb
```

## Run

On computer A:

```lua
vnb server 55001
```

On computer B:

```lua
vnb client 55001 60 8 512 20
```

Arguments:

```text
vnb client [channel] [pings] [seconds] [payloadBytes] [rateHz]
```

Example above means:

```text
channel:      55001
ping packets: 60
stream time:  8 seconds
payload:      512 bytes per packet
send rate:    20 packets/second
```

Use `0` for the rate to blast as fast as the computer can send:

```lua
vnb client 55001 60 8 512 0
```

## What It Measures

- RTT using local `os.clock()`
- Approximate one-way time using `os.epoch("utc")` timestamps from both computers
- Packet loss during ping and stream tests
- Payload throughput in bytes/second

One-way timing assumes both computers share the same server clock, which is normally true inside one Minecraft server. Treat it as an approximation, and trust RTT most.
