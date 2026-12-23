# Neron Bracelet SDK

Build your own iPhone or Android app for your Neron bracelet. No account, no server, no Neron app needed. Your app talks to the bracelet directly over Bluetooth.

> **Version 0.1, early.** The code is tested with recorded packets and a simulated bracelet, but **not yet on a real Neron bracelet**. Something may need fixing once it is. Please [open an issue](../../issues) if it does not work with yours.

## What you can read

| | |
|---|---|
| Steps | every 15 minutes, with distance |
| Heart rate | every 5 minutes, and a live measurement |
| Sleep | light, deep, REM and awake, per night |
| Battery | level and charging |

Your app runs on the phone, not on the bracelet. The SDK cannot put apps on the bracelet, make it vibrate or record sound.

## Start without a bracelet

Both versions include a simulated bracelet, so you can build your app before yours arrives. Its data is made up.

## iPhone (iOS 15 or newer)

In Xcode: **File > Add Package Dependencies**, then paste

```
https://github.com/Neron-Org/Neron-bracelet-sdk
```

Add `NSBluetoothAlwaysUsageDescription` to your Info settings with a sentence saying why you need Bluetooth.

```swift
import NeronBracelet

let central = BraceletCentral()            // keep this as long as you need the connection
for try await found in central.scan() {
  let bracelet = try await central.connect(found)
  let week = try await bracelet.sync()
  for day in week.days { print(day.date, day.totalSteps ?? "no steps read") }
  break
}
```

No bracelet yet: `let bracelet = BraceletClient(SimulatedBracelet())`.

For a ready-made screen, add the `NeronBraceletDemo` product too and show `BraceletDemoView()`. Bluetooth needs a real iPhone; the simulated bracelet also works in the Simulator.

## Android (8.0 or newer)

The quickest start: download this repository, open the `android` folder in Android Studio and run `sample`.

For your own app, download `neron-bracelet.aar` from [Releases](../../releases), put it in `app/libs` and add:

```kotlin
dependencies {
  implementation(files("libs/neron-bracelet.aar"))
  implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
}
```

```kotlin
// Ask for BraceletCentral.permissions first. The sample shows how.
val central = BraceletCentral(context)
val bracelet = central.connect(central.scan().first())
val week = bracelet.sync()
week.days.forEach { println("${it.date} ${it.totalSteps ?: "no steps read"}") }
bracelet.disconnect()
```

No bracelet yet: `val bracelet = BraceletClient(SimulatedBracelet())`.

## Use it with any AI

The SDK gives you plain data, so you can send it to whichever AI you like. This is health data: ask the person first, and keep AI keys on a server, not inside your app.

Not a programmer? Open this folder in Claude Code, Codex or another coding agent and say what you want. `AGENTS.md` tells it how everything works.

## Good to know

- The bracelet talks to one phone at a time. If it does not show up, disconnect it from the other one.
- The search looks for the Bluetooth name we expect. If yours is called something else, use `scan(namePrefixes: [])` on iPhone or `scan(emptyList())` on Android to see everything nearby.
- `missing` lists what the bracelet did not answer. Show it as missing, not as zero.
- `sync()` sets the bracelet's clock and switches its heart rate log to every 5 minutes.
- The bracelet keeps only the last days, so read it at least once a week.
- The readings are estimates from a wellness band. They are not for diagnosing or monitoring any illness, and not for emergencies.

## Tests

```bash
swift test
```

```bash
cd android && ./gradlew :bracelet:testReleaseUnitTest
```

MIT licence. Parts are based on colmi_r02_client by Wesley Ellis, see `LICENSE`. How the bracelet talks: [docs/PROTOCOL.md](docs/PROTOCOL.md).
