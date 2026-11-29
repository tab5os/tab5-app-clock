# Clock

`com.tab5os.clock`: a first-party Tab5OS app. It was split out of the `tab5os` system image (see `tab5os/docs/app-split-plan.md`); its history comes from `tab5os/firmware/sys/apps/clock/`.

## Develop

Needs the Tab5OS app SDK (`tab5-sdk`): `uv tool install /path/to/tab5-sdk`.

```sh
tab5 pair 123456 --host tab5-xxxx.local    # once; the code is in the Tab5 status bar
tab5 check
tab5 run --watch                           # installs to /sd/apps/com.tab5os.clock and relaunches on save
tab5 logs -f
tab5 test                                  # runs the selfcheck command
```

While this app is still built into the firmware, the built-in copy shadows the one `tab5 run` installs (a `com.tab5os.*` id in `/sys/apps` always wins). `tab5 run` warns about it. Test on a board running a firmware without the bundled copy.

## Release

```sh
tab5 pack && tab5 sign --key <first-party key>   # dist/com.tab5os.clock-<version>.tba(.sig)
```
