# MyTorrent — your own iOS torrent app

A small, original BitTorrent client for iPhone and iPad (iOS 16+),
written in SwiftUI. It downloads from magnet links and .torrent files
and saves files where the iOS Files app can see them.

## What it can do

- Add magnet links (paste, or tap a magnet link in Safari)
- Open .torrent files from Files / Safari / other apps
- HTTP and UDP trackers, many peers at once, piece checking (SHA-1)
- Pause, resume, delete, progress + speed + peer count
- Resume after closing the app (finished pieces are kept)
- Share/open completed files

## Limits (version 1)

- No DHT: a magnet link must contain trackers (`tr=...` in the link),
  which most magnet links do. .torrent files work as long as they
  contain a tracker.
- No uploading/seeding.
- Keep the app open while downloading. iOS suspends apps in the
  background, so long downloads should run with the app on screen.
  Progress is saved either way.
- Only download content you have the right to download.

## Build the IPA (no Mac needed)

1. Create a free account at https://github.com if you don't have one.
2. Create a new **public** repository, for example `MyTorrent`
   (public = free macOS build minutes).
3. Upload **all files in this folder** to the repository, keeping the
   folder structure — including the hidden `.github` folder.
   Easiest: unzip, then drag everything into GitHub's
   "uploading an existing file" page. If `.github` does not upload by
   dragging, create the file `.github/workflows/build-ipa.yml` in the
   GitHub web editor and paste its contents.
4. Open the **Actions** tab. The "Build MyTorrent IPA" workflow runs
   automatically (or press **Run workflow**).
5. When it finishes (about 5–15 minutes), open the run and download
   the **MyTorrent-unsigned-ipa** artifact. Inside it is
   `MyTorrent-unsigned.ipa`.

## Install on your iPhone (sideloading)

The IPA is unsigned, so Apple will not install it directly. Use
AltStore or SideStore, which sign it with your own free Apple ID:

1. Install AltStore (https://altstore.io) or SideStore on your iPhone.
   AltStore needs AltServer on a Windows PC or Mac on the same Wi-Fi
   for the first install and for refreshes.
2. In AltStore/SideStore, choose **+** / **Install .ipa** and pick
   `MyTorrent-unsigned.ipa`.
3. Sign in with your Apple ID when asked. This is Apple's own
   free-developer signing; the app is signed only for your phone.
4. With a free Apple ID the app expires after **7 days** — open
   AltStore/SideStore and tap **Refresh** before it expires.
   Your downloads and progress are not lost when refreshing.

## Change the app name / icon

- Name: `CFBundleDisplayName` in `project.yml`.
- Bundle ID: `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`
  (keep it unique, e.g. `com.yourname.mytorrent`).
- Icon: replace
  `MyTorrent/Assets.xcassets/AppIcon.appiconset/AppIcon.png`
  with any 1024×1024 PNG (no transparency).

## If the build fails

Open the failed step in GitHub Actions, copy the red error text, and
send it to Muse — it can fix the code and give you updated files.

Build status: retrying after the first run was cancelled while queued.
