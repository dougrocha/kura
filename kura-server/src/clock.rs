use std::time::{Duration, Instant};

#[expect(clippy::disallowed_methods, reason = "the one place that reads the clock")]
pub(crate) fn now() -> Instant {
    Instant::now()
}

#[expect(clippy::disallowed_methods, reason = "the one place that sleeps")]
pub(crate) async fn sleep(how_long: Duration) {
    tokio::time::sleep(how_long).await;
}
