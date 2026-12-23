# How the bracelet talks

Learned from colmi_r02_client (MIT) and public notes about bands of this type. Not yet checked on a real Neron bracelet.

The band keeps the wearer's local clock time and knows no time zone.

## Short channel

Write `6e400002-b5a3-f393-e0a9-e50e24dcca9e`, notify `6e400003-b5a3-f393-e0a9-e50e24dcca9e`.

Every packet has 16 bytes: command, 14 bytes of data, and the sum of the first 15 bytes (lowest 8 bits). An answer starts with the same command. With the highest bit set it means "not supported".

| Command | Question | Answer |
|---|---|---|
| 1 | set time: year, month, day, hour, minute, second as BCD, then 1 | any |
| 3 | battery | percent, charging |
| 21 | heart rate of a day: local midnight as if it were UTC, 4 bytes, low byte first | packet 0: count, minutes per reading. Packet 1: 4 bytes time, 9 readings. Then 13 readings each |
| 22 | heart rate log: `1` reads, `2, 1, minutes` sets | on, minutes |
| 67 | steps: days ago, `0x0f, 0, 0x5f, 1` | one packet per 15 minutes: date as BCD, slot, index, count, 2 unused, steps, metres |
| 105 | live heart rate: `1, 1` | type, error, bpm (0 while looking) |
| 106 | stop: `1, 0, 0` | |

## Long channel

Write `de5bf72a-d711-4e47-af26-65e3012a5dc7`, notify `de5bf729-d711-4e47-af26-65e3012a5dc7`.

A frame is `0xbc`, type, length (2 bytes), CRC-16/MODBUS of the body (2 bytes), body. Low byte first. Frames arrive in pieces.

Type `0x27` with body `0xff, 1` asks for sleep. The answer holds the number of nights, then for each: days ago, 1 unused, start and end in minutes after midnight (2 bytes each), then pairs of stage and minutes until the night is full. Stages: 2 light, 3 deep, 4 REM, 5 awake.

Some firmware answers only after `0x4a` (a name) and `0x30` (hello).
