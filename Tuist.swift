import ProjectDescription

// Marks the project root for Tuist. Without it Tuist looks for a `.git` DIRECTORY, which a
// git worktree (where `.git` is a file) does not have.
let tuist = Tuist(project: .tuist())
