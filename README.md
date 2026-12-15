# burn-audio-cd

Burn a CUE sheet (BIN/WAV/FLAC/MP3 sides) to a Red Book audio CD that plays
in standalone CD players.

## Why this exists

A raw `.bin` is headerless, so nothing in the file says "44.1 kHz, 16-bit,
stereo, little-endian." `cdrecord` assumes *big-endian* for headerless audio
input, while rippers like riptape write *little-endian* — burn the `.bin`
directly and every sample comes out byte-swapped, which sounds like loud
digital static.

This script splits each side into per-track WAV files first. A WAV header
states the rate, width, channel count, and byte order explicitly, so no tool
downstream has to guess.

## Requirements

- `bash`, `awk`, `dd` (standard on any Linux system)
- [`ffmpeg`/`ffprobe`](https://ffmpeg.org/) for audio conversion
- `cdrdao` for burning (`apt install cdrdao`); not needed with `-n`

## Usage

```sh
./burn-audio-cd.sh [options] <album.cue>
```

```
Options:
  -d DEVICE   Burner device            (default: auto -- every optical drive
                                        is checked and the one holding a
                                        blank CD-R/CD-RW is used)
  -s SPEED    Write speed              (default: 8 -- low speed reads back
                                        more reliably in old players)
  -o DIR      Write WAVs to DIR and keep them (implies -k)
  -n          Convert only, do not burn (implies -k). Use this to audition
              the WAVs before spending a disc.
  -B          Blank a CD-RW before writing
  -k          Keep the temporary WAVs and print their location
  -y          Do not ask for confirmation before burning
  -h          Show this help
```

### Example

```sh
./burn-audio-cd.sh -d /dev/sr0 -s 4 -y ripped/album.cue
```

## Notes

- Converts every `AUDIO` track in the cue to CD-DA WAV (44.1 kHz / 16-bit /
  stereo), burns them disc-at-once as an audio CD, then removes the
  temporary WAVs.
- Burns in DAO/SAO mode, so tracks are gapless and the disc is finalized.
- Burns with `cdrdao` from a generated TOC file (`burn.toc`). Earlier versions
  used `wodim`, which failed in several ways for audio: it locks all its
  memory and runs out under a normal user's 8 MiB `RLIMIT_MEMLOCK`
  ("Cannot open SCSI driver"); its `cuefile=` CD-TEXT path accepts only one
  `FILE` per cue; and it wrongly reports some current drives as unable to
  write disc-at-once.
- If a burn fails, the WAVs and TOC are kept so a retry does not repeat the
  conversion. cdrdao refuses to start on a disc it cannot write, so check the
  disc with `cdrdao disk-info` before discarding it. If it reports 0
  capacity after an aborted run, eject and reinsert it.
- Data tracks (`MODE1`/`MODE2`) in a mixed-mode cue are skipped, not burned.
- If the cue has `PERFORMER`/`TITLE`/`SONGWRITER`/`COMPOSER`/`ARRANGER`/
  `MESSAGE` lines (album- and/or track-level), or an album `CATALOG`
  (UPC/EAN) or per-track `ISRC` code, that data is burned to the disc as
  CD-TEXT (`CATALOG` and `ISRC` are written to the Q sub-channel regardless
  of CD-TEXT support). Needs a CD-TEXT capable burner and drive to read the
  rest back; discs still play fine without either.
- Before converting, every optical drive (`/dev/sr*`) is listed with the disc
  it holds, read from udev's `ID_CDROM_MEDIA_*` properties. The burn is
  refused unless the chosen drive holds a blank CD-R or CD-RW (or, with `-B`,
  any CD-RW). The disc is checked again just before writing, in case it was
  swapped during conversion.
- Use CD-R, not CD-RW — many standalone players cannot read CD-RW.

## License

MIT
