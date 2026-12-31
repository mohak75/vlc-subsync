# SubSync

[![Tests](https://github.com/mohak75/vlc-subsync/actions/workflows/test.yml/badge.svg)](https://github.com/mohak75/vlc-subsync/actions/workflows/test.yml)

VLC extension that syncs subtitles to the audio.

I get my subtitles through VLSub and a lot of them don't line up with the movie.
You can nudge the delay by hand in VLC, but that gets old, and it doesn't help
when the subtitles slowly drift. This listens to the movie, works out where
people are talking and shifts the subtitle file to match.

![SubSync window](docs/screenshot.jpg)

## Install

Needs VLC 3. Only tested on macOS so far. It should run on Linux too but I
haven't tried it. No Windows support yet.

On a Mac:

```bash
mkdir -p ~/Library/"Application Support"/org.videolan.vlc/lua/extensions && curl -fL https://raw.githubusercontent.com/mohak75/vlc-subsync/main/subsync.lua -o ~/Library/"Application Support"/org.videolan.vlc/lua/extensions/subsync.lua
```

Or clone the repo and run `sh install.sh`, which handles Linux as well.

Restart VLC afterwards. To remove it, delete `subsync.lua` from that folder.

## Usage

Play the movie and open VLC > Extensions > SubSync (it's in the View menu on
Linux). Your subtitle is probably selected already, so just hit Sync. A full
movie takes something like 10 to 30 seconds.

If you don't have a subtitle yet, grab one with VLSub (comes with VLC) and press
Refresh.

The synced file replaces the old one, so VLC picks it up next time too. The
original is kept next to it as `whatever.srt.unsynced`, and Undo puts it back.

## What it can fix

- wrong delay, up to 5 minutes either way
- drift from a frame rate mismatch (23.976, 24 and 25 fps)
- subtitles made for a different cut, where the delay changes partway through

If the subtitle belongs to some other movie it tells you and leaves the file
alone.

It only does srt, vtt, ass and ssa files. Subtitles inside the mkv or mp4 can't
be changed. It also needs at least 20 spoken lines to work with, and the movie
has to be a file on your computer, not a stream.

The language doesn't matter, English subs on a Korean movie are fine. ffmpeg is
optional but makes it about twice as fast (without it VLC does the decoding).
Nothing gets uploaded anywhere.

## Does it work?

For a plain delay or the wrong frame rate, yes. Different cuts are hit and miss.

The test was 16 movies and episodes with known good timing, messed up in
different ways and then synced. A run counts as right if no more than 1% of the
lines end up over half a second off. The settings were tuned on some of the same
movies, so expect a bit worse on yours.

- already fine, delayed or wrong frame rate: 80 out of 80 right
- different cuts: 40 out of 64 right. 11 more had up to 8% of the lines off, 10
  were worse than that and 3 were refused
- subtitles from the wrong movie: all 240 refused

Cuts go wrong when there are only a few lines before or after them, or when loud
action covers the dialogue. It can say it's done and still have part of the
movie off, so skip through the movie after syncing one of those. Undo gets you
back.

## How it works

ffmpeg or VLC decodes the audio, and that gets boiled down to a loudness curve
of the voice range, 100 values per second. With 5.1 sound the ffmpeg version
mostly uses the center channel since that's where the dialogue is.

Then it slides the subtitle times along the curve, trying every delay within 5
minutes and the usual frame rate ratios, and keeps the one where the subtitles
overlap the speech best. The right one sticks out by a lot. If enough lines
agree, the delay is allowed to change mid-movie, which is how different cuts get
handled. Each part has to fit well by itself for that, otherwise loud scenes get
mistaken for cuts. After that it rewrites the timestamps and nothing else.

The code is all in [subsync.lua](subsync.lua).

## Tests

```bash
lua5.1 tests/run.lua
```

No movies or VLC needed.

If something breaks, open an issue with your VLC version, your OS and what the
SubSync window said.

## See also

[ffsubsync](https://github.com/smacke/ffsubsync) and
[alass](https://github.com/kaegi/alass) do this from the command line.

MIT licensed.
