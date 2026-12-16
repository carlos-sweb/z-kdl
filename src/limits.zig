//! Safety limits for z-kdl to prevent stack overflow, CPU DoS, or OOM on hostile inputs.
pub const max_input_bytes: usize = 64 * 1024 * 1024;
pub const max_depth: usize = 256;
pub const max_comment_depth: usize = 256;
pub const max_nodes: usize = 1_000_000;
pub const max_number_digits: usize = 4096;
pub const max_indent_spaces: usize = 64;
