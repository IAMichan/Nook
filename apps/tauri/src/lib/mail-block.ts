// Mails an answer writes for the user to send, shown as a mail card instead of a block of text (parity with
// `MailTemplate.swift` on the Mac). An answer writes one as a ```mail block (also ```email, ```e-mail, ```eml): header
// lines (`To:`, `Cc:`, `Bcc:`, `Subject:`, `From:`, also in the five app languages), a blank line, then the text. A
// quote that reads as a mail (headers at the top, or a greeting and a sign-off) becomes a card too, and so does a quote
// under a list of headers (`- **To:** …`, `- **Subject:** …`, `- **Text:**`). A `Draft:` header holds the link of a
// draft the agent already saved in the user's mailbox: the card shows that draft and opens it instead of sending it.

export interface MailTemplate {
  from: string;
  to: string;
  cc: string;
  bcc: string;
  subject: string;
  body: string;
  /** The link of the saved draft this mail is (`Draft: https://…`); empty for a mail still to send. */
  draft: string;
}

export type MarkdownSegment = { kind: "markdown"; text: string } | { kind: "mail"; mail: MailTemplate };

/** The fence languages that hold a mail. */
export const mailLanguages = new Set(["mail", "email", "e-mail", "eml"]);

type Header = "from" | "to" | "cc" | "bcc" | "subject" | "draft";

/** Header names, lowercased, in English, Dutch, German, French and Spanish. */
const headers: Record<string, Header> = {
  from: "from", van: "from", von: "from", de: "from", sender: "from", afzender: "from",
  to: "to", aan: "to", an: "to", "à": "to", a: "to", para: "to", recipient: "to", recipients: "to",
  ontvanger: "to", ontvangers: "to", destinataire: "to", destinataires: "to", "empfänger": "to",
  cc: "cc", kopie: "cc", copie: "cc", copia: "cc",
  bcc: "bcc", cci: "bcc", cco: "bcc", bkopie: "bcc",
  subject: "subject", onderwerp: "subject", betreff: "subject", objet: "subject", asunto: "subject",
  draft: "draft", "saved draft": "draft", concept: "draft", entwurf: "draft", brouillon: "draft", borrador: "draft",
};

/** Labels a list puts before the text of a mail (`- **Text:**`), lowercased, in the five app languages. */
const bodyLabels = new Set([
  "text", "body", "message", "tekst", "bericht", "inhoud", "inhalt", "nachricht", "texte", "texto", "mensaje", "cuerpo",
]);

/** Words a mail opens with, lowercased, in the five app languages. */
const greetings = [
  "hi", "hello", "hey", "dear", "good morning", "good afternoon", "good evening",
  "hoi", "ha", "hallo", "beste", "lieve", "geachte", "goedemorgen", "goedemiddag", "goedenavond", "dag",
  "liebe", "lieber", "sehr geehrte", "sehr geehrter", "guten tag", "moin",
  "bonjour", "bonsoir", "cher", "chère", "salut", "madame", "monsieur",
  "hola", "estimado", "estimada", "buenos días", "buenas tardes", "querido", "querida",
];

/** Lines a mail closes with, lowercased, without their trailing punctuation. */
const signOffs = new Set([
  "regards", "kind regards", "best regards", "best", "cheers", "thanks", "thank you", "sincerely", "yours sincerely",
  "all the best", "warm regards",
  "groet", "groeten", "met vriendelijke groet", "met vriendelijke groeten", "vriendelijke groet", "hartelijke groet",
  "hartelijke groeten", "groetjes", "liefs", "dank", "bedankt", "alvast bedankt", "mvg", "gr",
  "grüße", "gruß", "viele grüße", "beste grüße", "mit freundlichen grüßen", "lg", "vg",
  "cordialement", "bien à vous", "bien cordialement", "salutations", "merci", "à bientôt", "bises",
  "saludos", "un saludo", "atentamente", "un abrazo", "gracias", "cordiales saludos",
]);

const emptyMail = (): MailTemplate => ({ from: "", to: "", cc: "", bcc: "", subject: "", body: "", draft: "" });

/** The address in a header value written as a link: `<https://…>` or `[Open](https://…)`. */
function link(value: string): string {
  let text = value.trim();
  const open = text.indexOf("](");
  if (open >= 0 && text.endsWith(")")) text = text.slice(open + 2, -1);
  if (text.startsWith("<") && text.endsWith(">")) text = text.slice(1, -1);
  return text.trim();
}

/** The saved draft to open: an http(s) link with a host and no user name. */
export function draftUrl(mail: MailTemplate): string | null {
  try {
    const url = new URL(mail.draft);
    return (url.protocol === "https:" || url.protocol === "http:") && url.host && !url.username ? url.href : null;
  } catch {
    return null;
  }
}

/** A line of its own that holds only the link of a saved draft (`Draft: https://…`). */
function draftLine(line: string): string | null {
  const parsed = header(line.trim());
  if (!parsed || parsed[0] !== "draft") return null;
  const draft = link(parsed[1]);
  return draftUrl({ ...emptyMail(), draft }) ? draft : null;
}

/** The header a line opens (`**Subject:** Hello` too) and its value; null when the line is text. */
function header(line: string): [Header, string] | null {
  const plain = line.replaceAll("**", "").replaceAll("__", "").trim();
  const colon = plain.indexOf(":");
  if (colon < 0) return null;
  const name = plain.slice(0, colon).trim().toLowerCase();
  const kind = name.length <= 14 ? headers[name] : undefined;
  return kind ? [kind, plain.slice(colon + 1).trim()] : null;
}

/** Reads header lines from the top of `text`; the rest is the body. Null when headers are needed and none came. */
function read(text: string, needsHeaders: boolean): MailTemplate | null {
  const lines = text.split("\n");
  const mail = emptyMail();
  let found = 0;
  while (lines.length) {
    const trimmed = lines[0].trim();
    if (!trimmed) {
      lines.shift();
      // The blank line after the headers starts the text; one before any header is skipped.
      if (found > 0) break;
      continue;
    }
    const parsed = header(trimmed);
    if (!parsed) break;
    mail[parsed[0]] = parsed[0] === "draft" ? link(parsed[1]) : parsed[1];
    found += 1;
    lines.shift();
  }
  if (needsHeaders && found === 0) return null;
  mail.body = lines.join("\n").trim();
  return mail;
}

/** The mail in a ```mail block. Without any header line, all of it is the text. */
export function fencedMail(body: string): MailTemplate {
  return read(body, false) ?? { ...emptyMail(), body: body.trim() };
}

function opensWithGreeting(line: string): boolean {
  const lower = line.trim().toLowerCase();
  if (!lower.endsWith(",") || [...lower].length > 60) return false;
  return greetings.some((g) => lower === `${g},` || lower.startsWith(`${g} `));
}

function isSignOff(line: string): boolean {
  return signOffs.has(line.trim().toLowerCase().replace(/[,.!]+$/, ""));
}

/** A quote that is a mail: it opens with mail headers, or with a greeting and closes with a sign-off near its end. */
export function quotedMail(text: string): MailTemplate | null {
  const withHeaders = read(text, true);
  if (withHeaders && (withHeaders.to || withHeaders.subject) && withHeaders.body) return withHeaders;
  const lines = text.split("\n").map((l) => l.trim()).filter(Boolean);
  if (lines.length < 3 || !opensWithGreeting(lines[0]) || !lines.slice(-3).some(isSignOff)) return null;
  return { ...emptyMail(), body: text.trim() };
}

/** The headers of one list item (`**To:** a@b.nl, **Cc:** c@b.nl (both)` holds two); null when it is no header line. */
function listHeaders(item: string): [Header | null, string][] | null {
  const text = item.trim();
  const starts = [...text.matchAll(/\*\*([^*:\n]{1,14}):\*\*/g)].map((m) => m.index ?? 0);
  if (starts.length && text.slice(0, starts[0]).trim()) return null;
  const segments = starts.length ? starts.map((s, i) => text.slice(s, starts[i + 1] ?? text.length)) : [text];
  const found: [Header | null, string][] = [];
  for (const segment of segments) {
    const line = segment.trim().replace(/[,;]+$/, "");
    const parsed = header(line);
    if (parsed) {
      found.push(parsed);
      continue;
    }
    const plain = line.replaceAll("**", "").trim();
    if (!plain.endsWith(":") || !bodyLabels.has(plain.slice(0, -1).toLowerCase())) return null;
    found.push([null, ""]);
  }
  return found;
}

/** An address value as a list writes it: `[jan@b.nl](mailto:jan@b.nl) (he asked)` is `jan@b.nl`. */
const address = (value: string) => value.replace(/\[([^\]]*)\]\([^)]*\)/g, "$1").split(" (")[0].trim();

/** A quote under a list that holds only the mail's headers: the mail an answer laid out as a list. */
export function listedMail(items: string[], quote: string): MailTemplate | null {
  const body = quote.trim();
  if (!items.length || items.length > 8 || !body) return null;
  const mail = { ...emptyMail(), body };
  for (const item of items) {
    const parsed = listHeaders(item);
    if (!parsed) return null;
    for (const [kind, value] of parsed) {
      if (kind === "subject") mail.subject = value;
      else if (kind === "draft") mail.draft = link(value);
      else if (kind) mail[kind] = address(value);
    }
  }
  return mail.to || mail.subject ? mail : null;
}

const listItem = /^\s*(?:[-*•+]|\d{1,3}[.)])\s+(.*)$/;

const fenceLanguage = (line: string) => line.slice(3).trim().split(/\s+/)[0]?.toLowerCase() ?? "";

/**
 * Splits Markdown into plain Markdown and mails. Other code blocks stay Markdown, also when they hold a quote or a
 * ```mail line. An unclosed ```mail block (an answer still streaming) runs to the end, like any code block.
 */
export function splitMailBlocks(source: string): MarkdownSegment[] {
  // Fast path: most answers hold no mail at all.
  if (!/```|^\s*>/m.test(source)) return [{ kind: "markdown", text: source }];
  const lines = source.split("\n");
  const segments: MarkdownSegment[] = [];
  let pending: string[] = [];
  const flush = () => {
    if (pending.some((l) => l.trim())) segments.push({ kind: "markdown", text: pending.join("\n") });
    pending = [];
  };
  let i = 0;
  while (i < lines.length) {
    const trimmed = lines[i].trim();
    if (trimmed.startsWith("```")) {
      const start = i;
      i += 1;
      while (i < lines.length && !lines[i].trim().startsWith("```")) i += 1;
      const end = Math.min(i, lines.length);
      i += 1;
      if (mailLanguages.has(fenceLanguage(trimmed))) {
        flush();
        segments.push({ kind: "mail", mail: fencedMail(lines.slice(start + 1, end).join("\n")) });
      } else {
        pending.push(...lines.slice(start, Math.min(i, lines.length)));
      }
      continue;
    }
    if (trimmed.startsWith(">")) {
      const start = i;
      const quote: string[] = [];
      while (i < lines.length && lines[i].trim().startsWith(">")) quote.push(lines[i++].trim().slice(1).trim());
      // The list right above the quote may hold the mail's headers; it then becomes part of the card.
      let top = pending.length;
      while (top > 0 && !pending[top - 1].trim()) top -= 1;
      let listStart = top;
      while (listStart > 0 && listItem.test(pending[listStart - 1])) listStart -= 1;
      const items = pending.slice(listStart, top).map((l) => l.match(listItem)![1]);
      const listed = items.length ? listedMail(items, quote.join("\n")) : null;
      const mail = listed ?? quotedMail(quote.join("\n"));
      if (mail) {
        if (listed) pending = pending.slice(0, listStart);
        flush();
        segments.push({ kind: "mail", mail });
      } else {
        pending.push(...lines.slice(start, i));
      }
      continue;
    }
    pending.push(lines[i]);
    i += 1;
  }
  flush();
  attachDraftLink(segments);
  return segments.length ? segments : [{ kind: "markdown", text: source }];
}

/**
 * The link of a saved draft on a line of its own (`Draft: https://…`) after the one mail of an answer goes into that
 * mail's card, which opens it; the line itself is left out.
 */
function attachDraftLink(segments: MarkdownSegment[]) {
  const mails = segments.flatMap((s, i) => (s.kind === "mail" ? [i] : []));
  if (mails.length !== 1) return;
  const at = mails[0];
  const mail = (segments[at] as { kind: "mail"; mail: MailTemplate }).mail;
  if (mail.draft) return;
  for (let i = at + 1; i < segments.length; i += 1) {
    const segment = segments[i];
    if (segment.kind !== "markdown") continue;
    const lines = segment.text.split("\n");
    const line = lines.findIndex((l) => draftLine(l) !== null);
    if (line < 0) continue;
    mail.draft = draftLine(lines[line])!;
    lines.splice(line, 1);
    if (lines.some((l) => l.trim())) segment.text = lines.join("\n");
    else segments.splice(i, 1);
    return;
  }
}
