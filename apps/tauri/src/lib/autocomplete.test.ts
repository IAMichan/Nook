import { describe, expect, it } from "vitest";
import {
  appRule, cleanSite, composerCompletionDelay, formatComposerModelChoice, nextChunk, normalizeApp, offByDefault,
  parseComposerModelChoice, siteEnabled, siteRule,
  withAppRule, withSiteRule, withoutSiteRule, type AutocompleteSettings,
} from "./autocomplete";

const base = { apps: {}, sites: {} } as unknown as AutocompleteSettings;

describe("autocomplete helpers", () => {
  it("takes the next word like the Mac", () => {
    expect(nextChunk(" there, my friend.")).toBe(" there");
    expect(nextChunk(", my friend.")).toBe(",");
    expect(nextChunk(" friend.", true)).toBe(" friend.");
    expect(nextChunk(" one two", false, true)).toBe(" one ");
    expect(nextChunk(" nook.app is")).toBe(" nook.app");
    expect(nextChunk("   ")).toBe("");
  });

  it("matches apps by exe name", () => {
    expect(normalizeApp("Code.EXE")).toBe("code");
    const patterns = ["WindowsTerminal.exe", "KeePass*.exe"];
    expect(offByDefault("WindowsTerminal", patterns)).toBe(true);
    expect(offByDefault("KeePassXC.exe", patterns)).toBe(true);
    expect(offByDefault("notepad.exe", patterns)).toBe(false);
  });

  it("keeps only rules that differ from the default", () => {
    expect(appRule(base, "slack").learn).toBe(true);
    let s = withAppRule(base, "Slack.exe", { enabled: "off", midLine: "inherit", leaveTab: false, learn: true, instructions: "" });
    expect(appRule(s, "slack").enabled).toBe("off");
    s = withAppRule(s, "SLACK", { enabled: "inherit", midLine: "inherit", leaveTab: false, learn: false, instructions: "" });
    expect(appRule(s, "slack").learn).toBe(false);
    s = withAppRule(s, "SLACK", { enabled: "inherit", midLine: "inherit", leaveTab: false, learn: true, instructions: " " });
    expect(Object.keys(s.apps)).toEqual([]);
  });

  it("cleans website hosts and manages per-website rules", () => {
    expect(cleanSite("https://www.Mail.Google.com/mail/u/0?tab=rm")).toBe("mail.google.com");
    expect(cleanSite("www.github.com:443/IAMichan/Nook")).toBe("github.com");
    expect(cleanSite("  docs.rs  ")).toBe("docs.rs");
    expect(cleanSite("localhost")).toBeNull();
    expect(cleanSite("not a site.com")).toBeNull();
    expect(cleanSite("")).toBeNull();

    let s = withSiteRule(base, "https://www.Mail.Google.com/mail", { enabled: "off", instructions: "Formal" });
    expect(Object.keys(s.sites)).toEqual(["mail.google.com"]);
    expect(siteEnabled(s, "www.mail.google.com")).toBe(false);
    expect(siteRule(s, "MAIL.GOOGLE.COM").instructions).toBe("Formal");

    s = withSiteRule(s, "mail.google.com", { enabled: "inherit", instructions: "Formal" });
    expect(siteEnabled(s, "mail.google.com")).toBe(true);

    s = withoutSiteRule(s, "www.mail.google.com");
    expect(Object.keys(s.sites)).toEqual([]);
  });

  it("parses and formats composer model choices", () => {
    expect(parseComposerModelChoice("")).toEqual({ kind: "same" });
    expect(parseComposerModelChoice(undefined)).toEqual({ kind: "same" });
    expect(parseComposerModelChoice("brain")).toEqual({ kind: "brain" });
    expect(parseComposerModelChoice("local:qwen2.5:3b")).toEqual({ kind: "local", model: "qwen2.5:3b" });
    expect(parseComposerModelChoice("local:   ")).toEqual({ kind: "same" });
    expect(parseComposerModelChoice("api:openai:gpt-4.1-mini")).toEqual({
      kind: "api",
      provider: "openai",
      model: "gpt-4.1-mini",
    });
    expect(parseComposerModelChoice("api:claude:")).toEqual({ kind: "api", provider: "claude", model: "" });
    expect(parseComposerModelChoice("api::model")).toEqual({ kind: "same" });

    expect(formatComposerModelChoice({ kind: "same" })).toBe("");
    expect(formatComposerModelChoice({ kind: "brain" })).toBe("brain");
    expect(formatComposerModelChoice({ kind: "local", model: " llama3.2 " })).toBe("local:llama3.2");
    expect(formatComposerModelChoice({ kind: "api", provider: "openrouter", model: " openai/gpt-4o-mini " })).toBe(
      "api:openrouter:openai/gpt-4o-mini",
    );
  });

  it("uses short debounce for local composer models and longer pause for remote APIs", () => {
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "" }, false, false)).toBe(120);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "" }, false, true)).toBe(90);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 10, composerModel: "local:qwen" }, false, false)).toBe(40);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "api:ollama:qwen" }, false, false)).toBe(120);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "api:openai:gpt-4o-mini" }, false, false)).toBe(450);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "api:openai:gpt-4o-mini" }, false, true)).toBe(250);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "brain" }, false, false)).toBe(450);
    expect(composerCompletionDelay({ engine: "local", delayMilliseconds: 120, composerModel: "brain" }, true, false)).toBe(120);
  });
});
