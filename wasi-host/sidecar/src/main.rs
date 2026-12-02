use anyhow::Result;
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .init();

    if let Err(error) = wasi_host_p2pd::run().await {
        tracing::error!(error = %format_args!("{error:#}"), "sidecar terminated");
        std::process::exit(1);
    }
}

#[allow(dead_code)]
fn assert_error_type(_: Result<()>) {}
