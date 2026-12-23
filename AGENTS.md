# For coding agents

This SDK reads a screenless wrist band over Bluetooth, from an iPhone or Android app. The person you work for may not write code. Build what they ask for, run it, and explain in plain words.

## Files
- `Sources/NeronBracelet` Swift. `android/bracelet` Kotlin. Same file names and same behaviour: change both, and both tests.
- `BraceletProtocol` bytes in and out. `BraceletClient` `sync`, `battery`, `measureHeartRate`. `BraceletCentral` Bluetooth. `SimulatedBracelet` a pretend band.
- `Sources/NeronBraceletDemo` and `android/sample` are small example screens.
- `docs/PROTOCOL.md` the packets.

## Rules
- A missing reading is missing. Never show it as zero and never invent numbers.
- Say clearly when data comes from `SimulatedBracelet`.
- Health data stays on the phone unless the person agrees to send it somewhere, including to an AI service. Never put an AI key inside an app.
- Not a medical device. No diagnoses and no alarms someone could rely on.
- There is no known command to make the band vibrate, record sound or run apps. Do not promise that.
- Bluetooth does not work in the iPhone Simulator. Use `SimulatedBracelet` there.
