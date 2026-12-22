# Changelog

## 0.1.1 (2026-12-22)

- An avatar address with no file name (`https://cdn.example`, `https://cdn.example/dir/`) or with a bare `?` or `#` at the end is now refused with a clear error. Before, the page asked for a file that does not exist.
- The example page and the README use the current browser client (0.2) and its site key.

## 0.1.0 (2026-12-02)

- First release: `StorkLiveAvatar` processor. Tested with Pipecat 1.17.0.
