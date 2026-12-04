import { describe, expect, it } from "vitest";
import type { WorkspaceSettings } from "./api";
import { missingRoot, moveTargets, parentFolder, projectDisplayName, trimPath } from "./relocation";

function makeSettings(overrides: Partial<WorkspaceSettings> = {}): WorkspaceSettings {
  return {
    defaultProvider: "claude",
    defaultModels: {},
    defaultEfforts: {},
    defaultProfiles: {},
    defaultMode: "agent",
    defaultIsolation: "folder",
    defaultPermission: "acceptEdits",
    worktreeRoot: "",
    autoArchiveDays: 0,
    showCost: false,
    agentTools: true,
    steerByDefault: true,
    autoResumeLimited: true,
    lastProject: "",
    favoriteProjects: [],
    recentProjects: [],
    projectOverrides: {},
    ...overrides,
  };
}

describe("session relocation helpers (AG-145)", () => {
  it("trims whitespace and trailing slashes while keeping root intact", () => {
    expect(trimPath(" /code/app/ ")).toBe("/code/app");
    expect(trimPath("C:\\code\\app\\")).toBe("C:\\code\\app");
    expect(trimPath("/")).toBe("/");
  });

  it("picks project root when working directory is inside it, else working directory", () => {
    expect(missingRoot({ projectPath: "/code/app", workingDirectory: "/code/app/web" })).toBe("/code/app");
    expect(missingRoot({ projectPath: "/code/app/", workingDirectory: "/code/app" })).toBe("/code/app");
    expect(missingRoot({ projectPath: "/code/app", workingDirectory: "/code/application" })).toBe("/code/application");
    expect(missingRoot({ projectPath: "/code/app", workingDirectory: "/tmp/scratch" })).toBe("/tmp/scratch");
    expect(missingRoot({ projectPath: "C:\\code\\app", workingDirectory: "C:\\code\\app\\sub" })).toBe("C:\\code\\app");
  });

  it("computes parent folders for POSIX and Windows paths", () => {
    expect(parentFolder("/code/app")).toBe("/code");
    expect(parentFolder("/app")).toBe("/");
    expect(parentFolder("C:\\code\\app\\")).toBe("C:\\code");
    expect(parentFolder("C:\\app")).toBe("C:\\");
    expect(parentFolder("")).toBeUndefined();
  });

  it("builds deduplicated move targets excluding current, archived, and remote runs", () => {
    const settings = makeSettings({
      favoriteProjects: ["/a", "/archived"],
      recentProjects: ["/b/", "/a", "/current"],
      projectOverrides: {
        "/archived": { archived: true },
        "/custom": { name: "Custom App" },
        "/b": { name: "Bravo" },
      },
    });
    expect(moveTargets(settings, { projectPath: "/current/", remote: null })).toEqual(["/a", "/b", "/custom"]);
    expect(
      moveTargets(settings, {
        projectPath: "/current",
        remote: { machineId: "m1", name: "box", host: "box", port: 22, directory: "/current" },
      }),
    ).toEqual([]);
    expect(projectDisplayName(settings, "/custom/")).toBe("Custom App");
    expect(projectDisplayName(settings, "/a")).toBe("a");
  });
});
