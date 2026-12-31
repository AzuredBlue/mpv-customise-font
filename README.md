# customise_font

A script for MPV that allows you to modify the font easily, cycling between your favourite fonts.
Supports scaling for PlayRes, adding LayoutRes, and only modifying the default font.
Works for both ASS and non-ASS (SRT, etc.) subtitles. Saves your changes as well.

![The same subtitle shown in six fonts while cycling through presets with expressive-osc](https://raw.githubusercontent.com/AzuredBlue/mpv-customise-font/media/demo.webp)

## Installation

Git clone the repository inside your scripts folder:

```sh
cd ~/.config/mpv/scripts
git clone --single-branch https://github.com/AzuredBlue/mpv-customise-font.git
```

No other programs are needed. mpv 0.42 or newer is recommended for the playback fallback. Local Matroska and external ASS detection do not require `sub-text/ass-full` (see [How it works](#how-it-works)).

## Usage

Press `k` to cycle forwards, `K` to cycle backwards, and `Ctrl+k` to toggle between the normal and alternate font size (the normal size multiplied by `alternate_font_scale`). You can also press `Ctrl+r` to reload the styles and apply any modifications you made to `custom-styles.lua` on-the-fly.

When [expressive-osc](https://github.com/AzuredBlue/expressive-osc) provides its script UI, messages and the editor follow its theme automatically. The counter shows the preset position, and **Original** restores the file’s own ASS style. Without it, the script uses mpv messages and its built-in editor.

### Live editing

Press `Alt+k` to edit styles live. Pause on a subtitle to see each change on the same line.

Use ↑ and ↓ to choose a field. Type a value or use ← and →. On a color, press → to open the picker, then ↑ and ↓ to choose a channel and − or + to change it. Shift+← and Shift+→ change it by ten. You can also drag each slider. Page Up and Page Down switch presets without losing drafts.

Enter saves edits directly to `custom-styles.lua`, creating it if needed. Esc discards pending changes. Existing ASS strings stay strings, and edits to table presets override shared defaults only for the selected preset. Setting Blur to Auto uses `blur = false` to override a shared blur value.

### Custom styles

Create `custom-styles.lua` in the script directory to replace the built-in list. Existing lists of ASS strings still work unchanged. You can also mix strings and tables, with optional shared defaults for the tables.

```lua
return {
    defaults = {
        bold = true,
        color = "#FFFFFF",
        outline = 1.2,
        outline_color = "#000000",
        shadow = 0.5,
        shadow_color = "#00000080",
        margin = 20,
    },
    styles = {
        { font = "Trebuchet MS", size = 23, bold = false, outline = 2 },
        { font = "Gandhi Sans", size = 24, extra = "Spacing=1" },
        "FontName=Netflix Sans,Bold=-1,Outline=1.3,Shadow=0,Blur=3",
    },
}
```

- Without defaults, a simple list like `return { "FontName=Arial,Outline=2", { font = "Noto Sans" } }` works too.
- Use `#RRGGBB` or `#RRGGBBAA` colors. The last two digits set opacity from `00` (transparent) to `FF` (opaque). Tables also accept `blur`, `secondary_color` and raw ASS parameters in `extra`.
- Sizes use the 640×360 PlayRes baseline. A preset's `size` or `FontSize` overrides `ass_font_size`. The editor shows these base values before scaling. SRT doubles size, outline and shadow. Vertical margin and secondary color apply to ASS only.
- An empty `""` means no override at all. It is added automatically to the end of the list if you leave it out.
- For non-ASS subtitles, the same styles are converted to `sub-font`, `sub-bold`, `sub-color`, `sub-border-color`, `sub-shadow-color`, `sub-border-size`, `sub-shadow-offset` and `sub-blur`. Only entries with a `FontName` are used for them.

### Key bindings

The default keys can be changed in your `input.conf`, using the script's name (the name of its folder, with `-` replaced by `_`):

```
k       script-binding mpv_customise_font/cycle_styles_forward
K       script-binding mpv_customise_font/cycle_styles_backward
Ctrl+k  script-binding mpv_customise_font/toggle_font_size
Ctrl+r  script-binding mpv_customise_font/reload
Alt+k   script-binding mpv_customise_font/edit_style
```

### Options

Options can be set in `script-opts/customise_font.conf`. This file is also created automatically to save the selected style and size.

| Option | Default | Description |
| --- | --- | --- |
| `debug` | `no` | Print which fonts and styles are detected and replaced. |
| `set_sub_pos` | `yes` | Raise the subtitles slightly by setting `sub-pos=98`. |
| `only_modify_default_font` | `yes` | Only override the styles used for dialogue, leaving signs, songs, etc. untouched. If `no`, every style is overridden. |
| `raise_readahead` | Ignored | Accepted for compatibility. Detection no longer changes mpv’s cache settings. |
| `ass_font_size` | `0` | ASS font size (at 640x360, scaled by PlayRes). `0` keeps the subtitle's own size unless the style sets `FontSize`. Around `26` works well. |
| `conserve_style_color` | `yes` | When the dialogue styles use several outline colours (e.g. a different colour per character), keep the original colours instead of replacing them. |
| `default_font_size` | `44` | Font size for non-ASS subtitles. |
| `alternate_font_scale` | `0.95` | Multiplier applied to the font size when the alternate size is enabled with `Ctrl+k`. Values between 0.9 and 1.1 are recommended. |
| `blacklist` | Built-in exclusions | A nonempty list of Lua patterns separated by `;` or `,` replaces the built-in exclusions. Patterns match lowercase style names. The built-in rules recognize signs, songs, credits, notes and typesetting, and treat `OP` and `ED` as words so names like `RED` remain eligible. |

`ass_index`, `non_ass_index` and `alternate_size` are saved by the script when mpv closes, so there is no need to modify them manually.

## How it works

The disadvantage of simply using an override, is that it won't work on all files. This is because not all files have the same PlayRes.
To fix this, we can simply get the PlayRes it uses, and divide it by the default PlayRes values. This gives us a scale factor that we can use
to multiply the overrides values. If the video isn't 16:9, `LayoutResX`/`LayoutResY` are also reset, since they can mess up the subtitles.

With `only_modify_default_font=yes`, the script leaves forced tracks and tracks labelled as signs or songs alone unless the title also identifies full subtitles or dialogue. For embedded subtitles, it can select a single clearly named dialogue family directly from the header. When the header is ambiguous, the script applies its best eligible guess before reading the index. This lets dialogue use the preset while the drive is busy. A misleading header can briefly select the wrong styles.

- For local external `.ass` files it reads up to 512 KiB plus one byte to check for truncation. When it sees the whole file it can use the observed styles even on short tracks.
- For local Matroska files it looks for subtitle block offsets in Cues. It samples across the track, preferring single start times over layered effects. It tries up to 24 samples, stopping after 12 successfully read samples without a vote. It checks a 500 ms budget between samples. A slow filesystem call can take longer. Large index or track sections (over 2 MiB each), compressed tracks and missing offsets can prevent direct sampling.
- A completed sample with no dialogue restores the original overrides. If sampling is unavailable, times out or leaves the font undecided, the script keeps its best eligible guess. On mpv 0.42+, the script watches events during playback to confirm or replace the guess. This fallback stops on a decision, after 64 votes or 256 nonempty subtitle updates, or when the track changes. It never seeks, polls, hides subtitles, changes subtitle delay or increases readahead.

Partial samples need at least four distinct start times, 80% of eligible votes and a spread of at least 100 seconds. This reduces the chance of mistaking an opening song for dialogue. Positioned text, drawings, karaoke and inline font changes do not vote. The size cutoff applies only to immediate header guesses.

A provisional guess covers all eligible styles sharing the selected font and exact size. Confirmed overrides are more selective. The script includes recognized dialogue variants such as italics and flashbacks, and avoids adding unrelated styles just because the font matches. ASS overrides apply to an entire style. If a release uses one style for both signs and speech, they cannot be separated this way.

## Tests

Run `luajit tests/run.lua` from this folder to check dialogue detection and ASS scaling.
