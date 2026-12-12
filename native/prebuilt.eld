;; Prebuilt native modules attached to GitHub releases.
;; Written by .github/workflows/native.yml: one entry per source hash (the
;; first 16 hex digits of the SHA-256 of native/*.c in byte order), mapping
;; each architecture to its module's SHA-256.
;; `niwa-native-install' loads a download only when it matches.
(("04c72bdb7f13a9aa" ("aarch64" . "9c9a22e7da30d6d59fc2def551411ac053d6358124105ff7b43ce70656dbba61") ("x86_64" . "172819c255b09c9909a5d17d7431e7b6d82aa926b9326429d954a125e01ea667")))
