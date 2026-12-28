# Doodlin

Write or draw on a tablet or phone and paste it into a saved input box on this Mac.

A menu bar app serves the page on port 4747. The other device only needs a browser on the same Wi-Fi.

## Install

1. Download `Doodlin-<version>.dmg` from [Releases](https://github.com/sanil-23/doodlin/releases/latest), open it and drag Doodlin to Applications. It needs macOS 14 or later and runs on Apple silicon and Intel.
2. Open Doodlin. macOS will say it can't check the app, because it isn't notarised by Apple. Click **Done**, then go to System Settings > Privacy & Security, scroll down and click **Open Anyway**. This is only needed once.
3. Look for the "d" in the menu bar, then follow the steps under **Set up**.

## Build it yourself

```bash
./build.sh
```

```bash
open build/Doodlin.app
```

`release.sh` makes the disk image for a release.

## Set up

1. Allow Doodlin in System Settings > Privacy & Security > Accessibility.
2. Menu bar icon > **Pair a tablet or phone…**, then scan the code.
3. Click into any input box and press Control + Option + Command + I to save it.
4. On the tablet, choose the box, write or draw, and tap **Paste + Enter** to send it, or **Paste** to only fill the box.

Enter is not pressed if the text or PDF does not show up in the box first.

To keep the Accessibility permission between builds, create a self-signed **Code Signing** certificate named
`Inputter Signer` in Keychain Access (Certificate Assistant). `build.sh` picks it up. Without it, allow Doodlin again after each build.
If it is switched on but not working, run `tccutil reset Accessibility local.inputter` and allow it again.

## The scratchpad

- Draw with a pen, finger or mouse. Pen pressure changes the line width, and once a pen is used, a resting palm is ignored.
- Paste a screenshot with Command + V, drop it on the page, or tap **Add image**, then draw on top.
- One finger moves the page once you've used a pen (the **Finger** button on the page changes this); two fingers (or scrolling) always do. Pinch (or Command + scroll) zooms, and **More space** moves down.
- Pasting leaves the page as it is until you tap **Clear page**. **History** keeps the last 100 pastes in that browser; tap one to carry on from it.
- The page has no edges. A drawing too big for one readable image is pasted as a PDF, split in the gaps between things.
  The button says **Paste PDF** when that will happen. PDFs are kept in `~/Library/Caches/Inputter` for a day, then removed at the next PDF.
- Keys: P pen, M marker, E eraser, V move, Command + Z undo, Command + Return paste, Command + Shift + Return paste and press Enter.
- The page is kept in that browser if you reload. Boxes used most recently come first.
- To open it on this Mac: menu bar icon > **Open board on this Mac**.

## How a box is found again

- While it stays open: through a direct reference.
- After a restart: by its labels, position and place in the window. If two boxes match equally, nothing is pasted.
- If a different page, chat or file is showing, it asks on the tablet first. Some apps don't reveal which chat is open; the page says so for those boxes.

## Limits

- The Mac must be awake and unlocked. The target app comes forward briefly.
- Password boxes are refused.
- The connection is plain HTTP: anyone able to watch your Wi-Fi traffic could read it. Only private network addresses are accepted, and each device must be paired.

The logo is drawn in `art/*.svg`; after changing it, run `art/make-icons.sh`, then build.

The app used to be called Inputter. Its hidden ID (`local.inputter`), signing certificate and data folders keep that name, so permission, pairing and saved boxes carry over.

Data is in `~/Library/Application Support/Inputter`. It holds box names, window titles and layout clues, never what was typed.
If saving a box fails, `last-failed-register.txt` there says what the app revealed.

## Licence

[MIT](LICENSE)
