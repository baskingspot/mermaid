//! Mermaid diagrams to SVG in Zig, with no browser and no Node.
//!
//! This repository is a scaffold. The corpus under `corpus/` and the notes
//! under `docs/slop/` define the work; no renderer is implemented here.

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
