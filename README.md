<img src="Resources/AppIcon.png" width="128" alt="Camera icon">

# Camera

A fast camera app for Mac that keeps everything on this Mac.

- **Space** takes a photo instantly, or starts and stops a video in video mode (⌘1 photo, ⌘2 video). With a timer set, Space starts it, and Space or Esc cancels it. **⌘↩** skips the timer.
- Photos and videos go straight to `~/Pictures/Camera`. Change the folder in **Settings (⌘,)**.
- Pinch, use the slider, or press ⌘+ / ⌘- to zoom. Drag to move around, double-click to reset.
- Click a photo to open it, then **Copy** (⌘C) or **Edit** (⌘E) to draw on it. Saving an edit makes a new photo and keeps the original.
- **All** (⌘L) shows everything. Select several and press **Copy**. Arrow keys move around, Return opens.
- **⌘Z** brings back photos you moved to the Trash.
- If the save folder can't be used, such as an unplugged drive, photos and videos go to `~/Pictures/Camera` instead and Camera tells you.

## Install

1. Download the DMG from the [latest release](../../releases/latest), open it, and drag **Camera** into **Applications**.
2. Open Camera. The app isn't notarized by Apple, so macOS blocks it the first time. Go to **System Settings > Privacy & Security**, scroll down, and click **Open Anyway**.
3. Allow the camera, and the microphone if you want sound in videos.

Needs macOS 14 or later, on Apple Silicon or Intel.

## Build

Run `./build.sh`, then open `build/Camera.app`. Needs macOS 14 or later and Xcode. Run `./make-dmg.sh` to make the DMG and `swift test` to run the tests.
