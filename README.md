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
movie takes something like 10 to 40 seconds with ffmpeg installed. Without it a
long one can take 2 minutes.

If you don't have a subtitle yet, grab one with VLSub (comes with VLC) and press
Refresh.

The synced file replaces the old one, so VLC picks it up next time too. The
original is kept next to it as `whatever.srt.unsynced`, and Undo puts it back.

## What it can fix

- wrong delay, up to 6 minutes either way
- drift from a frame rate mismatch (23.976, 24 and 25 fps)
- subtitles made for a different cut, where the delay changes partway through

If the subtitle belongs to some other movie it tells you and leaves the file
alone. If it isn't sure about some part, say a long scene where you can't hear
anyone talk, it gives you the times so you can check there.

It only does srt, vtt, ass and ssa files. Subtitles inside the mkv or mp4 can't
be changed. It also needs at least 20 spoken lines to work with, and the movie
has to be a file on your computer, not a stream.

The language doesn't matter, English subs on a Korean movie are fine. ffmpeg is
optional but makes it a lot faster (without it VLC does the decoding).
Nothing gets uploaded anywhere.

## Does it work?

Nearly always, but don't expect 100%. Some scenes have no speech to go by and
some subtitle files are just wrong.

I took movies and episodes with known good timing, messed the subtitles up in
different ways and synced them. A run counts as right if no more than 1% of the
lines end up over half a second off. These are the results for 8 titles I kept
out of it while working on the matching (one movie, the rest are 24 minute
episodes):

- already fine, delayed, wrong frame rate or sloppy timing: 104 out of 104 right
- different cuts, up to 5 per movie: 276 out of 288 right. The other 12 had at
  most 4% of the lines off, and 9 of those came with a warning
- 2 to 20 minutes of the movie drowned out by noise or music, or silent: 281 out
  of 288 right. The other 7 had 8 to 54% of the lines off, 6 of them with a
  warning
- file starts late or ends early, so part of the subtitle isn't in it: 72 out of
  72 right

On the 16 titles I did use for tuning it's about the same. Subtitles from the
wrong movie were refused all 296 times. About 1 in 10 of the good ones got a
warning too, so a warning doesn't have to mean something is off.

What still goes wrong is mostly a few lines right next to a cut. With only 40
lines or so in the whole file it sometimes refuses a subtitle that would have
been fine. Undo gets you back if it messes up.

## How it works

ffmpeg or VLC decodes the audio, and that gets boiled down to a loudness curve
of the voice range, 100 values per second. With 5.1 sound the ffmpeg version
mostly uses the center channel since that's where the dialogue is.

From the curve it works out what sounds like talking: how loud it is compared to
the seconds around it, how fast it goes up and down, and how many little gaps
there are. Then every subtitle line gets a score for every delay within 6
minutes. One line alone doesn't say much, but going through all of them in order
the right delay sticks out by a lot, and so does the spot where it changes if
the movie is a different cut. Lines in a scene where nothing can be made out just
keep the delay of the lines around them.

After that it rewrites the timestamps and nothing else.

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
