// Shows a page's Markdown (ADR-0066, "Pages"). The server stores the source and never renders it; this is the one place
// that does, and it is strict: no HTML passes through (HTML in a page shows as text), links are limited to web
// addresses, mail addresses and the console's own paths, and the only images are the page's own attachments, which
// the content security policy would otherwise refuse from anywhere else.

import ReactMarkdown from "react-markdown";
import remarkGfm from "remark-gfm";
import { Link } from "react-router";
import { apiUrl } from "../../api/client";

const ATTACHMENT = /^attachment:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i;

/** What kind of address a link is: external (a new tab), a console path, or not allowed. */
export function classifyLink(href: string, origin: string = window.location.origin): "external" | "internal" | "none" {
  const text = href.trim();
  if (/^(https?:\/\/|mailto:)/i.test(text)) {
    try {
      const u = new URL(text);
      return u.protocol === "https:" || u.protocol === "http:" || u.protocol === "mailto:" ? "external" : "none";
    } catch {
      return "none";
    }
  }
  // A path of the console: begins with "/" and then neither "/" nor "\" (a URL parser reads "//host" and "/\host" as
  // another host), stays on the console's origin, and is not the API's.
  if (!/^\/[^/\\]/.test(text) && text !== "/") return "none";
  try {
    const u = new URL(text, origin);
    if (u.origin !== origin) return "none";
    if (u.pathname === "/api" || u.pathname.startsWith("/api/")) return "none";
    return "internal";
  } catch {
    return "none";
  }
}

/** The address an `attachment:ID` reference shows: the preview of the page's own picture. */
export function attachmentSrc(ref: string): string | null {
  const m = ATTACHMENT.exec(ref.trim());
  return m ? apiUrl(`/attachments/${m[1]!.toLowerCase()}/preview`) : null;
}

/** react-markdown's own filter: whatever returns "" is dropped, so only these addresses reach an element. */
export function urlTransform(url: string, key: string): string {
  if (key === "src") return ATTACHMENT.test(url.trim()) ? url.trim() : "";
  return classifyLink(url) === "none" ? "" : url.trim();
}

export function Markdown({ source }: { source: string }) {
  return (
    <div className="markdown max-w-none break-words text-sm leading-relaxed [&_a]:text-accent [&_a]:underline [&_blockquote]:border-l-2 [&_blockquote]:border-line [&_blockquote]:pl-3 [&_code]:rounded [&_code]:bg-raised [&_code]:px-1 [&_h1]:mb-2 [&_h1]:text-xl [&_h1]:font-semibold [&_h2]:mb-2 [&_h2]:mt-4 [&_h2]:text-lg [&_h2]:font-semibold [&_h3]:mt-3 [&_h3]:font-semibold [&_li]:ml-5 [&_ol]:list-decimal [&_p]:my-2 [&_pre]:overflow-x-auto [&_pre]:rounded [&_pre]:bg-raised [&_pre]:p-2 [&_table]:my-2 [&_table]:border-collapse [&_td]:border [&_td]:border-line [&_td]:px-2 [&_td]:py-1 [&_th]:border [&_th]:border-line [&_th]:px-2 [&_th]:py-1 [&_ul]:list-disc">
      <ReactMarkdown
        remarkPlugins={[remarkGfm]}
        urlTransform={urlTransform}
        components={{
          a({ href, children }) {
            if (!href) return <>{children}</>;
            return classifyLink(href) === "internal" ? (
              <Link to={href}>{children}</Link>
            ) : (
              <a href={href} target="_blank" rel="noopener noreferrer">
                {children}
              </a>
            );
          },
          img({ src, alt }) {
            const shown = typeof src === "string" ? attachmentSrc(src) : null;
            return shown ? <img src={shown} alt={alt ?? ""} className="max-h-96 max-w-full rounded border border-line" /> : <>{alt ?? ""}</>;
          },
        }}
      >
        {source}
      </ReactMarkdown>
    </div>
  );
}
