# Change Log

All notable changes to the "pycalc" extension will be documented in this file.

Check [Keep a Changelog](http://keepachangelog.com/) for recommendations on how to structure this file.

## [1.0.0-macos] - macOS port

- macOS port of pycalc for Nextpad++.
- Embedded CPython resolved at runtime via `dlopen` (Python 3.8–3.13+), so the
  plugin dylib is universal (arm64;x86_64) and loads even when Python is absent
  (then it shows an install hint). Persistent interpreter — variables carry
  across lines, faithful to the Windows build.
- Enter-to-evaluate via the host-forwarded `SCN_CHARADDED`; result inserted with
  `SCI_ADDTEXT`; errors shown in an alert.
- "Evaluate selection" command (runs the selection as a code block).
- Enabled flag persisted to `pycalc.ini` (replaces the Windows registry value).

## [1.0.0] - 2024-12-19

- Initial release
