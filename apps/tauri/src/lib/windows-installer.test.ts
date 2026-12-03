// Nook's Windows setup is built from its own copy of Tauri's NSIS template (src-tauri/windows/installer.nsi), so a
// setup downloaded by hand updates an installed copy in place instead of asking to uninstall it first. That copy has
// to follow the Tauri CLI that fills it in.
import { describe, expect, it } from "vitest";
import config from "../../src-tauri/tauri.conf.json";
import template from "../../src-tauri/windows/installer.nsi?raw";
import lock from "../../package-lock.json";

describe("Windows setup template", () => {
  it("is the one tauri.conf.json builds with", () => {
    expect(config.bundle.windows.nsis.template).toBe("windows/installer.nsi");
  });

  it("was copied from the Tauri CLI that builds it", () => {
    const cli = lock.packages["node_modules/@tauri-apps/cli"].version;
    const copied = template.match(/^; Nook: template-version (\S+)$/m)?.[1];
    expect(copied, "copy the new CLI's installer.nsi and carry the \"Nook:\" changes over").toBe(cli);
  });

  it("updates an installed copy of the same or an older version in place", () => {
    expect(template).toMatch(/\$\{If\} \$WixMode = 0\s+\$\{AndIf\} \$R0 >= 0\s+StrCpy \$InPlace 1\s+Abort/);
    expect(template).toContain("!define MUI_PAGE_CUSTOMFUNCTION_PRE SkipIfPassiveOrInPlace\n!insertmacro MUI_PAGE_DIRECTORY");
    // In place, not as the in-app update: WebView2, shortcuts and the finish page work as for a new install.
    // Only `/UPDATE` sets update mode, in the setup's and the uninstaller's .onInit, as in Tauri's template.
    expect(template.match(/StrCpy \$UpdateMode 1/g)?.length).toBe(2);
  });

  it("removes the task that keeps Nook running on uninstall, not on update", () => {
    const section = template.slice(template.indexOf("Section Uninstall"));
    const removal = section.indexOf("Unregister-ScheduledTask");
    expect(removal, "the uninstaller removes Nook's scheduled task").toBeGreaterThan(0);
    // Inside the `$UpdateMode <> 1` block that also drops the Run key, so an update keeps the task.
    const guard = section.lastIndexOf("${If} $UpdateMode <> 1", removal);
    expect(section.slice(guard, removal)).toContain('DeleteRegValue HKCU "Software\\Microsoft\\Windows\\CurrentVersion\\Run"');
    expect(section.slice(guard, removal)).not.toContain("${EndIf}");
  });

  it("marks the full version and reads installs from before it", () => {
    expect(template).toContain('WriteRegStr SHCTX "${UNINSTKEY}" "NookFullVersion" "${VERSION}"');
    expect(template).toMatch(/ReadRegStr \$R8 SHCTX "\$\{UNINSTKEY\}" "NookFullVersion"/);
  });
});
