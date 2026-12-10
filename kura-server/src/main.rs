use std::path::PathBuf;

use clap::Parser;
use kura_core::{ConfigFile, LibraryPaths};
use kura_server::ServeArgs;

#[derive(Parser)]
#[command(version, about = "Serve a Kura library over HTTP")]
struct Args {
    /// Keep the whole library (images, database, thumbnails) under this folder
    /// instead of the current user's standard folders.
    #[arg(long)]
    library: Option<PathBuf>,

    /// Keep this device's sync state (its key, paired devices and restore
    /// marks) in this folder instead of your user's state folder.
    #[arg(long, env = "KURA_STATE")]
    state: Option<PathBuf>,

    #[command(flatten)]
    serve: ServeArgs,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let args = Args::parse();
    let config_file = ConfigFile::locate()?;
    let config = config_file.load()?;
    let paths = LibraryPaths::resolve(args.library.as_deref(), args.state.as_deref(), &config)?;
    kura_server::run(paths, config_file, args.serve).await
}
