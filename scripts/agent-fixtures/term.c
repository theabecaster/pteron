// The terminal of a recorded pane: the app's own libghostty-vt, which is also what a Rex server
// runs. It answers what a program asks (device attributes, cursor position, modes, Kitty flags,
// colours, sizes) and tells record-agent-fixtures.py what is on the screen.
#include <ghostty/vt.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  GhosttyTerminal t;
  uint16_t cols, rows;
  uint8_t *out;
  size_t cap, len;
} Pane;

static void on_write(GhosttyTerminal t, void *user, const uint8_t *data, size_t len) {
  (void)t;
  Pane *p = user;
  if (p->len + len > p->cap) return;
  memcpy(p->out + p->len, data, len);
  p->len += len;
}

static GhosttyString on_version(GhosttyTerminal t, void *user) {
  (void)t; (void)user;
  static const char name[] = "rex 1.0.1";
  return (GhosttyString){(const uint8_t *)name, sizeof name - 1};
}

static bool on_size(GhosttyTerminal t, void *user, GhosttySizeReportSize *out) {
  (void)t;
  Pane *p = user;
  *out = (GhosttySizeReportSize){.rows = p->rows, .columns = p->cols, .cell_width = 8, .cell_height = 17};
  return true;
}

static bool on_scheme(GhosttyTerminal t, void *user, GhosttyColorScheme *out) {
  (void)t; (void)user;
  *out = GHOSTTY_COLOR_SCHEME_DARK;
  return true;
}

Pane *pane_new(uint16_t cols, uint16_t rows) {
  Pane *p = calloc(1, sizeof *p);
  p->cols = cols;
  p->rows = rows;
  if (ghostty_terminal_new(NULL, &p->t, cols, rows) != GHOSTTY_SUCCESS) { free(p); return NULL; }
  GhosttyTerminalModeConfig clusters = {.mode = ghostty_mode_new(2027, false), .value = true};
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clusters);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_USERDATA, p);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)on_write);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_XTVERSION, (const void *)on_version);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_SIZE, (const void *)on_size);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, (const void *)on_scheme);
  GhosttyColorRgb fg = {0xad, 0xba, 0xc7}, bg = {0x22, 0x27, 0x2e}, cursor = {0x53, 0x9b, 0xf5};
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg);
  ghostty_terminal_set(p->t, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor);
  return p;
}

void pane_free(Pane *p) {
  ghostty_terminal_free(p->t);
  free(p);
}

// Parses output and returns the length of the terminal's answers, written to `out`.
size_t pane_feed(Pane *p, const uint8_t *data, size_t len, uint8_t *out, size_t cap) {
  p->out = out;
  p->cap = cap;
  p->len = 0;
  ghostty_terminal_vt_write(p->t, data, len);
  return p->len;
}

static int mode(Pane *p, uint16_t n, bool ansi) {
  GhosttyTerminalModeConfig m = {.mode = ghostty_mode_new(n, ansi), .value = false};
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_MODE, &m);
  return m.value;
}

// Cursor column and row, waiting to wrap, cursor visible, alternate screen, Kitty flags, rows of
// history, synchronized update open, insert mode, wraparound, focus reports asked for.
void pane_state(Pane *p, int out[11]) {
  uint16_t x = 0, y = 0;
  bool wrap = false, visible = false;
  GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
  uint8_t kitty = 0;
  size_t history = 0;
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap);
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible);
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kitty);
  ghostty_terminal_get(p->t, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &history);
  int all[11] = {x, y, wrap, visible, screen != GHOSTTY_TERMINAL_SCREEN_PRIMARY, kitty, (int)history,
                 mode(p, 2026, false), mode(p, 4, true), mode(p, 7, false), mode(p, 1004, false)};
  memcpy(out, all, sizeof all);
}

// The characters (0 for an empty cell) and style flags of a row, one of each per column.
void pane_row(Pane *p, uint16_t y, uint32_t *scalars, uint16_t *flags) {
  for (uint16_t x = 0; x < p->cols; x++) {
    scalars[x] = 0;
    flags[x] = 0;
    GhosttyPoint at = {.tag = GHOSTTY_POINT_TAG_ACTIVE, .value.coordinate = {.x = x, .y = y}};
    GhosttyGridRef ref = {0};
    GhosttyCell cell = 0;
    GhosttyStyle style = {0};
    if (ghostty_terminal_grid_ref(p->t, at, &ref) != GHOSTTY_SUCCESS) continue;
    if (ghostty_grid_ref_cell(&ref, &cell) != GHOSTTY_SUCCESS) continue;
    ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &scalars[x]);
    if (ghostty_grid_ref_style(&ref, &style) == GHOSTTY_SUCCESS) flags[x] = style.flags;
  }
}
