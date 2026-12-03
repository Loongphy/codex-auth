import cp from "node:child_process";

export const releaseOnlyCommitPattern = /^chore: release v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;
export const boilerplateTagNotePattern = /^release\s+v?\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/i;

export function parseTag(tag) {
  const match = /^v(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/.exec(tag);
  if (!match) return null;
  return {
    tag,
    major: Number(match[1]),
    minor: Number(match[2]),
    patch: Number(match[3]),
    prerelease: match[4] ?? null,
  };
}

export function compareIdentifiers(a, b) {
  const aIsNumeric = /^\d+$/.test(a);
  const bIsNumeric = /^\d+$/.test(b);
  if (aIsNumeric && bIsNumeric) {
    return Number(a) - Number(b);
  }
  if (aIsNumeric) return -1;
  if (bIsNumeric) return 1;
  return a.localeCompare(b);
}

export function compareSemver(a, b) {
  if (a.major !== b.major) return a.major - b.major;
  if (a.minor !== b.minor) return a.minor - b.minor;
  if (a.patch !== b.patch) return a.patch - b.patch;
  if (a.prerelease == null && b.prerelease == null) return 0;
  if (a.prerelease == null) return 1;
  if (b.prerelease == null) return -1;

  const aParts = a.prerelease.split(".");
  const bParts = b.prerelease.split(".");
  const len = Math.max(aParts.length, bParts.length);
  for (let i = 0; i < len; i += 1) {
    const aPart = aParts[i];
    const bPart = bParts[i];
    if (aPart == null) return -1;
    if (bPart == null) return 1;
    const cmp = compareIdentifiers(aPart, bPart);
    if (cmp !== 0) return cmp;
  }
  return 0;
}

export function choosePreviousTag(tags, current) {
  const olderTags = tags
    .filter((tag) => tag.tag !== current.tag)
    .filter((tag) => compareSemver(tag, current) < 0)
    .sort((a, b) => compareSemver(b, a));

  if (current.prerelease == null) {
    return olderTags.find((tag) => tag.prerelease == null)?.tag ?? null;
  }

  const sameCorePrerelease = olderTags.find(
    (tag) =>
      tag.major === current.major &&
      tag.minor === current.minor &&
      tag.patch === current.patch &&
      tag.prerelease != null,
  );
  if (sameCorePrerelease) return sameCorePrerelease.tag;

  return olderTags.find((tag) => tag.prerelease == null)?.tag ?? olderTags[0]?.tag ?? null;
}

export function selectPreviousTag(allTags, currentTag) {
  const parsedTags = allTags.map(parseTag).filter(Boolean);
  const parsedCurrentTag = parseTag(currentTag);
  return parsedCurrentTag
    ? choosePreviousTag(parsedTags, parsedCurrentTag)
    : allTags.find((t) => t !== currentTag) ?? null;
}

export function parseGitLog(rawLog) {
  return rawLog
    .split("\n")
    .filter(Boolean)
    .map((row) => {
      const [fullSha = "", shortSha = "", rawSubject = ""] = row.split("\x1f");
      return {
        fullSha,
        shortSha,
        subject: rawSubject.trim(),
      };
    });
}

export function pickAssociatedPullRequest(prs, fullSha) {
  return (
    prs.find((item) => item.merge_commit_sha === fullSha) ??
    prs.find((item) => item.merged_at != null) ??
    null
  );
}

export async function buildReleaseNotes({
  owner,
  repo,
  currentTag,
  previousTag,
  commits,
  lookupPullRequest = async () => null,
  tagNotes = "",
  log = () => {},
}) {
  const changeLines = [];
  for (const commit of commits) {
    const subject = (commit.subject ?? "").trim();
    if (!subject || releaseOnlyCommitPattern.test(subject)) continue;

    if (/\(#\d+\)$/.test(subject)) {
      changeLines.push(`- ${subject}`);
      continue;
    }

    let pr = null;
    try {
      pr = await lookupPullRequest(commit.fullSha);
    } catch (error) {
      log(`Could not query PR for ${commit.fullSha}: ${error.message}`);
    }

    if (pr) {
      const title =
        /^Merge pull request #\d+/.test(subject) && pr.title ? pr.title.trim() : subject;
      changeLines.push(`- ${title} (#${pr.number})`);
    } else {
      changeLines.push(`- ${subject} (${commit.shortSha})`);
    }
  }

  const bodySections = [];
  if (changeLines.length > 0) {
    bodySections.push("## What's Changed", ...changeLines);
  } else {
    bodySections.push("- No code changes detected.");
  }
  if (previousTag) {
    bodySections.push(
      "",
      `**Full Changelog**: https://github.com/${owner}/${repo}/compare/${previousTag}...${currentTag}`,
    );
  }
  const generatedBody = bodySections.join("\n").trim();

  let normalizedTagNotes = tagNotes.trim();
  if (boilerplateTagNotePattern.test(normalizedTagNotes)) {
    normalizedTagNotes = "";
  }

  const lines = [];
  if (normalizedTagNotes) {
    lines.push(normalizedTagNotes, "", "---", "");
  }
  lines.push(generatedBody);
  return `${lines.join("\n")}\n`;
}

export function readGitTags(execFileSync = cp.execFileSync) {
  return execFileSync("git", ["tag", "--sort=-version:refname"], { encoding: "utf8" })
    .split("\n")
    .map((s) => s.trim())
    .filter(Boolean);
}

export function readGitCommits(previousTag, currentTag, execFileSync = cp.execFileSync) {
  const range = previousTag ? `${previousTag}..${currentTag}` : currentTag;
  const raw = execFileSync(
    "git",
    ["log", "--first-parent", "--format=%H%x1f%h%x1f%s", range],
    { encoding: "utf8" },
  );
  return parseGitLog(raw);
}
