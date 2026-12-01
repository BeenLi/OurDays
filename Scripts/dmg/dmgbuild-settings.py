# dmgbuild settings for the OurDays DMG window (used by Scripts/release-mac-dmg.sh).
# Positions are in points inside the 640x420 window; background.png/@2x are
# drawn for exactly that size (source: background.html, rendered at 1x and 2x).
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild injects `defines`)
app_name = os.path.basename(app)

format = "UDZO"
compression_level = 9
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
hide_extensions = [app_name]

icon = defines.get("volume_icon") or None  # noqa: F821
background = defines["background"]  # noqa: F821

# 420 points of content plus the title bar, so the whole background shows.
window_rect = ((200, 140), (640, 448))
default_view = "icon-view"
show_toolbar = False
show_status_bar = False
show_pathbar = False
show_sidebar = False
show_tab_view = False
show_icon_preview = False

icon_size = 112
text_size = 13
arrange_by = None
icon_locations = {
    app_name: (170, 196),
    "Applications": (470, 196),
}
