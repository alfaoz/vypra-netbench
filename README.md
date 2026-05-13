# Vypra Stormglass 439

Raw modem latency and throughput tester for CC:Tweaked wireless or ender modems.

This uses `modem.transmit`/`modem_message` directly instead of `rednet`, so it is a closer test for the low-latency Vypra S1 control path.

## Install

```lua
wget https://raw.githubusercontent.com/alfaoz/vypra-netbench/main/vypra_stormglass_439.lua vnb
```

## Run

On computer A:

```lua
vnb server 55001
```

On computer B:

```lua
vnb client 55001 80 8 512 20 1
```

Arguments:

```text
vnb client [channel] [pings] [seconds] [payloadBytes] [rateHz] [lanes] [duplex]
```

Example above means:

```text
channel:      55001
ping packets: 80
stream time:  8 seconds
payload:      512 bytes per packet
send rate:    20 packets/second
lanes:        1 channel
duplex:       off
```

Use `0` for the rate to blast as fast as the computer can send:

```lua
vnb client 55001 80 8 512 0 1
```

Harsher tests:

```lua
vnb client 55001 100 10 4096 0 8 duplex
vnb client 55001 120 15 16384 0 16 duplex
```

## What It Measures

- RTT using `os.epoch("utc")`
- Approximate one-way time using `os.epoch("utc")` timestamps from both computers
- Packet loss during ping and stream tests
- Upload payload throughput
- Optional duplex download payload throughput
- Multi-lane stress across consecutive modem channels

One-way timing assumes both computers share the same server clock, which is normally true inside one Minecraft server. Treat it as an approximation, and trust RTT most.

CC:Tweaked modems can have up to 128 channels open at once. This tool caps stress lanes at 64.
