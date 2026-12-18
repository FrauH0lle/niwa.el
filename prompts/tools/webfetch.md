Fetch a complete HTTP or HTTPS URL.
Ordinary requests follow up to ten same-origin redirects, including same-host HTTP to HTTPS upgrades on default ports.
`REDIRECT:` names a destination not fetched; call `web-fetch` separately if that URL is in scope.
Each retrieval has 30 seconds including redirects.

HTML becomes readable text with Markdown links, without running JavaScript.
`![alt](url)` is a reference, not a downloaded image.
Other text, including Markdown and JSON, is returned verbatim.
Direct PNG, JPEG, GIF and WebP responses up to 10 MiB attach as media if the model accepts them; Lisp receives the summary.
PDFs return extracted text and, with durable session storage, a `read` address for PDFs up to 25 MiB.
Use the saved copy for scans, figures or failed extraction.
Other binary content fails.

YouTube watch and short links retrieve descriptions and available English captions, not video.
Each YouTube stage has its own timeout and can follow cross-origin redirects.
