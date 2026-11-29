# Linux: building the installable package

Build on **Ubuntu 22.04**. A bundle needs the glibc of the machine it was built
on or newer, so building on a later release produces an app that most
distributions in use cannot start. `Tools/package-linux.sh` refuses a bundle
that needs more than glibc 2.35.

## Build

```
Tools/build-ffmpeg.sh host
Tools/build-engines.sh host
swift build -c release --product VoxScriptaFFI \
    -Xlinker -lstdc++ -Xlinker -lgomp -Xlinker -rpath -Xlinker '$ORIGIN'
Tools/stage-linux.sh
Tools/fetch-whisper-model.sh
Tools/fetch-polish-model.sh desktop
(cd flutter/app && flutter build linux --release)
Tools/package-linux.sh
```

The package is `build/linux-package/voxscripta_<version>_amd64.deb`, about
1.2 GB, nearly all of it the two models.

Install it with apt, which fetches the dependencies; `dpkg -i` does not.

```
sudo apt install ./voxscripta_<version>_amd64.deb
```

## What the package script checks

It writes nothing unless:

- every shared library the app asks for is in the bundle or in the script's
  table of system libraries (the package's dependencies come from that table);
- no library searches a path outside its own folder;
- the engine is a release build, and both models are present;
- the licence texts of the bundled components are available to ship.

Libraries and programs the app only opens by name while running (the file
dialogs, `xdg-open`, the audio and OpenGL libraries) are listed by hand in
`RUNTIME_DEPENDS`. No check can find a missing one; only running the installed
package on a clean system can.

## What has been tried

On 29 November 2026, on a fresh Ubuntu 22.04 under WSL2: `apt install` of the
package, then, in the installed app, "Choose a file", a transcription and polish
of `jfk.wav`, a `.docx` export through the save dialog, and `apt remove`, which
left the projects in place.

## Not done

- Not tried on a real Linux machine, a desktop environment, a newer release or
  Debian. The applications-menu entry from the package has not been looked at.
- Recording from a microphone has not been tried with the installed package.
- x86-64 only, and the CPU must have AVX2.
- Debian, Ubuntu and their derivatives only. No rpm, Flatpak or AppImage.
- The package is not signed and is in no repository, so it does not update.
- The maintainer field has no contact address. Set `VOXSCRIPTA_MAINTAINER`.
- The licence notice has not had a legal review, including what the LGPL asks
  for on FFmpeg's source.
