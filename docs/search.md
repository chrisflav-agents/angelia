# Searching and filtering notifications

`GET /api/notifications` lists notifications, a page at a time, newest first. Every parameter is
optional, and they combine: a notification is listed if it passes all of them. API tokens see
only what their scope allows, as for any other request.

| Parameter | Meaning |
|---|---|
| `q` | A text search in the title, author, body and attachment names; syntax below. |
| `author` | Only notifications whose author (name and address) matches, in the same syntax: `author=Faber`, `author="Anna Faber"`, `author=anna@faber.example`. |
| `source` | Only from this source, by its name in the configuration. |
| `kind` | Only of this kind: `mail`, `message`, `PullRequest`, `Issue`, … as the source names it (shown as `kind` on each notification). |
| `since`, `until` | Only from this time on, and before that one (`until` is exclusive). By the time a notification is shown with (`time`). Unix seconds, a day (`2026-12-05`, from its start in UTC) or an ISO 8601 time (`2026-12-05T08:00:00+01:00`). |
| `state` | `inbox` (the default: not archived, not sent), `unread`, `sent`, `archived`, `starred` or `all`. |
| `label`, `thread` | Only with this label (id), only in this thread (`threadKey`). |
| `sort` | `newest` (the default), `oldest`, or `arrived` (newest by when it arrived). |
| `limit` | How many to a page, at most 500; 100 by default. |
| `before` | The cursor of the next page: `next` of the previous answer. |
| `preview` | `1` or `true`: bodies cut to their first 1000 characters. A search still looks at the whole body. |

The answer is `{"notifications": [...], "next": "<cursor>"}`; `next` is `null` on the last page.
Pages work the same with and without a search: pass `next` back as `before`, with the same other
parameters.

A `q` or `author` that cannot be read (see below), or a `since`/`until` that is not a time, is
answered with `400 Bad Request` and says why.

## Query syntax

| Query | Finds |
|---|---|
| `bootcamp bonn` | Both words, anywhere, in any order. Whole words: `boot` does not find `bootcamp`. |
| `"bootcamp bonn"` | The words next to each other, in this order, within one field (the title, the author, the body or an attachment name). |
| `anna@faber.example`, `e-mail` | A term with punctuation inside is such a phrase too: `anna faber example`, `e mail`. |
| `boot*` | Words starting with `boot`: `boot`, `bootcamp`. At least two letters before the `*`. |
| `"bootcamp bo*"` | A prefix within a phrase. |
| `-faber`, `-"bootcamp bonn"` | Without this word or phrase. A search needs at least one term that is not excluded. |

Words are what is between anything that is not a letter or a digit; punctuation in a query is
ignored the same way. The search box in the web interface finds the last word as you type it as
a prefix (typing `bootc` searches `bootc*`).

### Case, accents and umlauts

Words are compared *folded*, in the text and in the query alike:

- lower case, for Latin letters (words in other scripts match as written);
- without accents: `é` is `e`, `ñ` is `n`, `ä` is `a`, `ß` is `ss`, `æ` is `ae`;
- `ae`, `oe` and `ue` read as `a`, `o` and `u`, as German is written without umlauts.

So `Müller`, `MÜLLER`, `Mueller` and `muller` all find each other, as do `Grüße`, `Grüsse` and
`grusse`, and `Köln` and `Koeln`. The price is a few other words that coincide, such as `Bauer`
and `Baur`. Prefixes are folded too: `mue*` is `mu*`.

## How it works

Notification content is stored encrypted, so the database cannot index the text itself (nor
does the SQLite angelia is built with have FTS5). The search index holds, for each keyed hash
(SipHash-2-4 under a key derived from the database key) of a folded word, or of the first two,
three or six letters of one, the ids of the notifications that have it, packed two bytes to an
id in blocks of 1024 ids. A search looks up the hashes of its words, intersects their ids, and
checks the notifications left on their decrypted text, a page at a time, in the order of the
listing. Without the key the index reveals no word; it does reveal which notifications share
words, and how common a word is.

The index is kept with the notifications: written in the transaction that stores one, and again
when it is re-derived (`angelia replay`). Ids are never reused, so what the index still holds of
a deleted notification is never found, and what it holds of words a notification had before it
was re-derived is ruled out on its text.

New notifications are indexed as they are stored, and again when they are re-derived
(`angelia replay`). Notifications stored before the index existed (a database of schema
version 3) are indexed in the background once the server is unlocked, newest first; this
decrypts each one once and takes about four minutes for 50 000. Until it is done, searches
find them too, but more slowly, by their text.
