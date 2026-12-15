//! Safety limits for z-kdl to prevent stack overflow or OOM on hostile inputs.
pub const max_input_bytes: usize = 64 * 1024 * 1024;
pub const max_depth: usize = 256;
pub const max_comment_depth: usize = 256;
pub const max_nodes: usize = 1_000_000;
