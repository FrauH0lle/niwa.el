Fetch readable text from a URL, an image or PDF it serves, or a YouTube video's
description and transcript.

### When to use `web-fetch`

- Read an online source whose URL is known, including a web search result.

### When NOT to use `web-fetch`

- Discovering an unknown URL; web-search can find candidate sources.
- Downloading archives or other binary files, or interacting with a site's
  JavaScript application.

### How to use `web-fetch`

- Pass a complete http or https URL. HTML becomes readable text rather
  than raw markup, with links as markdown `[text](url)` you can fetch in turn.
  Embedded images appear where they occur as `![alt](url)`: only that
  reference was retrieved, not the image. Judge from the caption, the nearby
  text and the URL which images matter, and web-fetch just those;
  markdown, JSON and other text come back verbatim. An image is
  attached when the model accepts it, and a PDF becomes its extracted text,
  usually with a saved copy Read can open.
  Script-rendered or authenticated content may be unavailable.
- YouTube retrieval depends on available video metadata and captions. A missing
  transcript or failed fetch does not establish what the video says.
- Underlying fetches have a 30-second timeout; a multi-stage retrieval can take
  longer. Large returned text is persisted with a bounded preview and retrieval
  address. The extracted text may omit parts of the original page.

### Examples of good usage

<example>
web-fetch(url="https://docs.python.org/3/library/json.html")
</example>

### Examples of bad usage

<example>
web-fetch(url="Python json documentation")
<reasoning>
This is a search query, not a URL. Use web-search to discover the address.
</reasoning>
</example>
