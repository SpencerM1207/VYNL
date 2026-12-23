# Changelog

## 1.0.0 (Dec 23, 2026)

The first full release: a reworked EQ with a true Default setting, six tuner themes, and a full bug and performance pass.

### New
- **Default EQ setting:** the first preset button is now Default, your Mac's own sound with nothing in between. VYNL doesn't touch the audio at all on Default, and the System Audio Recording prompt only appears once you pick another preset. Each output remembers whether it's on Default or a preset.
- **Tuner themes:** Settings > Theme has six new looks next to the minimal palettes: Underglow, Flame Job, Candy Import, Chrome Night, Bass Boat and Carbon Drift. Each one changes the record, spectrum, EQ curve and knobs, background, buttons, seek bar and border. The minimal palettes look exactly as before.
- **Flame Job heat:** flames burn orange, then yellow and white-hot, and turn blue on the tallest peaks.
- **Theme font and color reset:** the Font menu has a "Theme font" option, and "Reset to theme colors" appears after you change a theme's colors.
- **Finer EQ controls:** sliders move in 0.1 dB steps, hold Option for fine adjustment, click into place at 0 dB, show their value while you drag or hover, and reset with a double-click. VoiceOver can adjust them too.
- **Live spectrum on Default:** Settings > Now Playing can keep the spectrum moving on Default. It only listens and doesn't change what you hear.

### Changed
- **More accurate EQ:** the sound now follows the sliders closely (within about half a dB at each band), and the curve shows what the EQ really does. VYNL lowers the level automatically so boosts don't clip, and shows "Preamp" when it does. Bands a device can't play at its sample rate are dimmed.
- **Cleaner sound:** a transparent limiter replaces the old soft clipper, preset changes no longer click, and with every band at 0 dB the sound passes through untouched.
- **Lower CPU and memory:** the EQ goes idle when nothing is playing, so the Mac can sleep again and Core Audio stops using CPU. The audio code and the spectrum are faster, timers stop when they aren't on screen, the SoundCloud player loads on first play, and cover art is decoded at a smaller size.
- **Reduce Motion and Low Power Mode:** decorative theme motion pauses with either one on. Reduce Motion also stops the record spinning.
- **AppleScript off the main thread:** Spotify and Music commands no longer freeze the player when an app is slow to answer.

### Fixed
- **EQ rebuilding while idle:** the EQ no longer tears itself down and rebuilds every half minute when nothing plays.
- **EQ after sleep or a Core Audio restart:** the EQ rebuilds itself after wake, a lost output device, a sample-rate change or a Core Audio restart. If no sound comes through, it pauses and tries again next time music plays instead of switching off.
- **Wrong source label:** VYNL's own SoundCloud player is no longer labeled as Spotify on the web, and Follow Spotify no longer shows a SoundCloud song.
- **Player focus:** sign-in popups and the eyedropper no longer close the player, Esc stays with web pages, and a record drag cut short still snaps and saves.
- **Record after a display change:** the record stays on its own display.
- **Seek bar:** dragging uses the current song's length.
- **Lyrics:** failed lookups are retried (on a timer, when the network comes back, and after wake) instead of being remembered as missing.
- **Transcription:** pausing the music keeps the lines heard so far on screen, and the capture recovers after an output change, wake or stall.
- **SoundCloud:** the player waits for the SoundCloud API, reloads when you're back online, recovers from a crashed web page, and the sign-in popup opens on the player's screen.
- **Quitting:** quitting from Terminal (`pkill VYNL`) now cleans up the EQ and the Now Playing helper.
- **Carbon Drift flicker:** the peak markers on the LED spectrum no longer flicker, and the carbon record no longer shimmers as it spins.

## 0.6.1 (Nov 17, 2026)

### Fixed
- **Player hidden on some desktops:** 0.6.0's fix didn't hold, and the player could still open invisibly on every desktop but one. The player now moves to the desktop you're on each time it opens, and a pinned player follows you when you switch desktops.

## 0.6.0 (Nov 17, 2026)

### New
- **Open at login:** Settings > General > Login starts VYNL when you log in.
- **Sound output switch:** click the speaker tag under the song title to pick speakers, headphones or any other output.
- **EQ per output:** each output remembers its own preset and custom curve, and the EQ switches automatically when the output changes.
- **Eyedropper:** a button next to each color in Settings picks a color from anywhere on screen, so you can match your wallpaper without knowing its hex code.
- **Scrolling titles:** long song titles scroll sideways while playing instead of being cut off.

### Changed
- **Close by clicking outside:** clicking empty desktop now closes the player, the same as clicking another app. The pin still keeps it open.
- **Settings icon:** now a small gear instead of sliders.
- **Easy install:** a ready-made app for Apple Silicon Macs is attached to each release and kept in `dist/VYNL.zip`, so friends don't need Xcode.

### Fixed
- **Player missing on one desktop:** on some desktops, clicking the record hid the record without showing the player. It now always opens on the desktop you're on.
- **EQ turning off between songs:** silence at the end of a song no longer switches the EQ off. The safety check now only runs until the EQ first hears sound.
- **Permission prompts after updates:** builds signed with a developer certificate keep their System Audio Recording and Automation permissions across updates.

## 0.5.0 (Oct 22, 2026)

- Music tab with Spotify, SoundCloud and Apple Music.
- Follow one app from the source tag or Settings.
- Lyrics transcription for songs LRCLIB doesn't have (macOS 26).
- Lyrics timing fixes for extended and remixed versions, with tap-to-sync and nudges.
