#![doc = include_str!("../README.md")]

/// Run once per lake, after `USE`.
pub const SETUP: &str = include_str!("../fts.sql");
/// Index the temporary table `new_doc`.
pub const ADD: &str = include_str!("../add.sql");
