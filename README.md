# LogoGlow

A menu bar app for the glowing Apple logo on the 2026 PROLED MacBook Pro.

- **Lock brightness**: pin the logo at any level up to **full brightness**, even with your screen dimmed in a dark room
- **Steady / Off**: always lit, or dark
- **Charging pulse**: in Steady, the logo slowly swells and drops while the Mac charges, faster when the battery is low. It double-blips when you plug in and settles when you unplug or hit full.
- **Lid-closed charge light**: close the lid while charging and the soft pulse keeps going under the lid. When charging finishes, the logo fades out and the Mac sleeps. The helper's `lidawake` turns off `pmset disablesleep` the moment the app stops checking in (90 s), or after 4 h, so a crash can't leave your Mac unable to sleep.
- **Breathe**: pulse at a speed you pick
- **Music**: flash on the beat of whatever your Mac is playing
- **Pulse brightness**: cap how bright pulses get, with an automatic softer level in a dark room so the logo doesn't light up your bedroom
- **Agents**: pulse while Claude Code is working, blink fast when it needs you

macOS ties the logo to your screen brightness and the light sensor, and Apple's
only setting is an off switch. LogoGlow gives you the rest.

## Install the app

```sh
git clone https://github.com/<you>/logoglow && cd logoglow
./build.sh            # builds ~/Applications/LogoGlow.app and opens it
```

- **Brightness lock** asks for your admin password once. That installs the `logoglow` CLI below as root and a sudoers rule that lets you run only that one binary. Remove both from the ••• menu.
- **Music** asks for Audio Recording permission. It taps system audio on-device to find the beat, and nothing is recorded or sent anywhere.
- **Agents**: press *Connect Claude Code*. That adds four hooks to `~/.claude/settings.json` (it backs up the old file first). They run `notifyutil -p dev.logoglow.agent.<working|idle|attention>`, and the app listens for those. Any other tool can post the same notifications.

## The CLI

```
$ logoglow
logo     on
override pinned at 1000 nits
logo     1000.0 nits  [##############################] 100%
screen    140.0 nits
room        4.0 lux
limits   1000.0 – 1000.0 nits
```

```sh
make && sudo make install
```

Needs a MacBook Pro with the PROLED XDR display and the Xcode command line tools (`xcode-select --install`).

## Use

| command | what it does |
| --- | --- |
| `logoglow` | show the logo's live brightness, screen nits and room lux |
| `logoglow watch` | same, live |
| `sudo logoglow max` | pin the logo at full brightness (1000 nits) |
| `sudo logoglow set 400` / `set 40%` | pin it at any level from 12.5 to 1000 nits |
| `sudo logoglow off` | turn the logo off (same as Apple's command) |
| `sudo logoglow auto` | undo everything, back to Apple's default |

The setting survives reboots. `sudo logoglow auto` fully reverts it.

## How it works

The logo is lit by LEDs behind the panel, driven by a PWM channel (`bklb-backlight`
in the IORegistry). `corebrightnessd` controls it through CoreBrightness's
`CBLEPWM*` modules, which turn **screen nits → logo nits** with a mapping curve,
then clamp the result between a floor and a ceiling picked from the **ambient light
level**. In a dark room the ceiling is just 180 nits.

All three curves can be overridden in the `com.apple.CoreBrightness` defaults domain
and are read when the daemon starts:

- `LEPWMBrightnessNitsMapping`
- `LEPWMLuxToMinNitsRestrictionMapping`
- `LEPWMLuxToMaxNitsRestrictionMapping`

`logoglow set N` writes all three as a flat line at `N` and restarts
`corebrightnessd` (launchd brings it straight back). The live readout comes from
the daemon's `LEPWMState` property, which needs no root.

The effects use a second, live lever that needs no root. Through `BrightnessSystemClient`,
any app can send `DisplayLogicalState` Blank (1) or Unblank (2). That makes the logo's
control module ramp its brightness factor to 0 or back to 1, over `LEPWMFactorFadeDuration`
seconds, which apps can also set. The screen and Night Shift ignore it. The keyboard
backlight would blank too, so every Blank is followed by a keyboard-only Unblank
(`setProperty:withKey:keyboardID:`), which keeps the keys lit. `ClamshellUpdate` also fades
the logo, but it drags the keyboard down with it, so LogoGlow doesn't use it.

Pulses can stop short of full brightness: LogoGlow fades up, reads the live `Factor` from
`LEPWMState` every ~12 ms, and turns around the moment it hits the target level.

Breathe, Music and Agents are timed sequences of these fades on top of whatever brightness
is locked. Effects pause while the screen sleeps. On quit, LogoGlow hands everything back
to macOS.

## Notes

- Undocumented system internals: a macOS update could change or remove them. If that happens, `sudo logoglow auto` still cleans up.
- Full brightness uses a little more battery.
- Not affiliated with Apple.

MIT licensed.
