Inspect one exact name in the running Emacs.
Missing symbols, documentation or recorded locations can return explanatory text rather than a tool error.
Use `kind` to disambiguate a function, variable or library with the same name.
`documentation` returns a docstring and `manual` looks up the symbol in Info; browse manuals at `info://`.
`value` returns the variable's global default, not a buffer-local binding.
Do not request credentials or private values.

`location` reports the recorded defining file or, for a library, its local `load-path` match and whether the same-named feature is loaded.
Library `source` must resolve inside a local `load-path` directory.
C source requires `find-function-C-source-directory`.
Source may differ from the loaded or advised definition.
