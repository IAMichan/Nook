import { describe, expect, it, vi } from "vitest";
import { linkOpensInNook, openFolderInTerminal, searchEngines } from "./open-in";

describe("Editor & browser", () => {
  it("opens an agent's link where chosen, and the other way with Ctrl", () => {
    expect(linkOpensInNook("app", false)).toBe(true);
    expect(linkOpensInNook("app", true)).toBe(false);
    expect(linkOpensInNook("system", false)).toBe(false);
    expect(linkOpensInNook("system", true)).toBe(true);
  });

  it("offers the Mac's search engines in its order", () => {
    expect(searchEngines.map((e) => e.id)).toEqual(["duckduckgo", "google", "bing", "brave", "kagi", "startpage", "ecosia"]);
  });

  it("focuses Nook's terminal only when the chosen terminal is built-in", async () => {
    const show = vi.fn();
    const builtInId = await openFolderInTerminal("/code/app", show, async () => "term-42");
    expect(builtInId).toBe("term-42");
    expect(show).toHaveBeenCalledWith("term-42");

    show.mockClear();
    const externalId = await openFolderInTerminal("/code/app", show, async () => null);
    expect(externalId).toBeNull();
    expect(show).not.toHaveBeenCalled();
  });
});
