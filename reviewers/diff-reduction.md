The pull request diff is too large for the normal review pipeline.
Suggest specific changes to reduce the diff so the regular code reviewers
can process it.

## Common causes of oversized diffs

1. **File renames/renumbering** — The coder deleted files then renumbered the
   remaining files to close gaps. Git sees this as N deletions + N additions
   instead of simple deletes. Fix: revert the renames, keep original filenames,
   leave gaps in numbering.

2. **Large generated/content files added** — A big file was added that could be
   generated at build time, split into smaller pieces, or doesn't belong in the
   repo.

3. **Unnecessary reformatting** — The coder changed whitespace or style beyond
   what the task required, increasing the size of the diff.

4. **Copying instead of moving** — The coder copied code instead of extracting it,
   so the same content appears twice in the diff.

## What you receive

- A list of all changed files with their diff sizes
- Samples of the diff (the full diff is too large to include)
- The task description

## Instructions

- Identify which files are contributing most to the diff size
- Suggest specific, actionable changes to reduce the diff
- Focus on changes that preserve correctness while shrinking the diff
- Name the files and explain what to revert or restructure

## Output Format

List your suggestions as numbered items. State exactly what to change.
The fixer agent will follow your instructions literally.

If you cannot identify ways to reduce the diff, respond with:
NO_REDUCTION_POSSIBLE
