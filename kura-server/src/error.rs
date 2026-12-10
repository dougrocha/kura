use axum::{
    Json,
    http::StatusCode,
    response::{IntoResponse, Response},
};
use kura_core::{Error, ErrorKind};

use crate::wire::ErrorBody;

pub(crate) enum ApiError {
    Core(Error),
    Request { status: StatusCode, code: &'static str, message: String },
}

// No `From` impls for axum's rejection types: this blanket impl would overlap
// them (kura-core could add `From<JsonRejection> for Error`), so rejections go
// through `ApiError::request` instead.
impl<E: Into<Error>> From<E> for ApiError {
    fn from(err: E) -> Self {
        Self::Core(err.into())
    }
}

impl ApiError {
    pub(crate) fn request(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self::Request { status, code, message: message.into() }
    }
}

pub(crate) type ApiResult<T> = Result<T, ApiError>;

fn status(kind: ErrorKind) -> StatusCode {
    match kind {
        ErrorKind::NotFound => StatusCode::NOT_FOUND,
        ErrorKind::Conflict => StatusCode::CONFLICT,
        ErrorKind::Invalid => StatusCode::BAD_REQUEST,
        ErrorKind::TooLarge => StatusCode::PAYLOAD_TOO_LARGE,
        ErrorKind::Unsupported => StatusCode::UNSUPPORTED_MEDIA_TYPE,
        ErrorKind::Forbidden => StatusCode::FORBIDDEN,
        ErrorKind::Upstream => StatusCode::BAD_GATEWAY,
        ErrorKind::Busy => StatusCode::SERVICE_UNAVAILABLE,
        ErrorKind::Internal => StatusCode::INTERNAL_SERVER_ERROR,
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (status, body) = match self {
            Self::Core(err) => {
                let kind = err.kind();
                if kind == ErrorKind::Internal {
                    kura_core::warn(format!("{err:?}"));
                }
                (status(kind), ErrorBody { code: err.code().to_owned(), message: err.to_string() })
            }
            Self::Request { status, code, message } => (status, ErrorBody { code: code.to_owned(), message }),
        };
        (status, Json(body)).into_response()
    }
}

/// Runs `work`, which reads or writes files, off the async threads.
///
/// A task that panicked or was cancelled is a bug or a shutdown, not a problem
/// with the setup. It is reported as an internal error: status 500, code
/// `internal` and the message `internal error`, which hides the cause from the
/// caller as `kura_core::Error::Internal` does; the cause goes to the warnings.
/// (`Error::Internal` can't be built outside kura-core, so this is a `Setup`
/// that says the same.)
pub(crate) async fn blocking<T, E>(work: impl FnOnce() -> Result<T, E> + Send + 'static) -> Result<T, E>
where
    T: Send + 'static,
    E: From<Error> + Send + 'static,
{
    tokio::task::spawn_blocking(work).await.map_err(|e| {
        kura_core::warn(format!("a background task stopped: {e}"));
        E::from(Error::Setup("internal error".to_owned()))
    })?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_blocking_task_that_panics_is_an_internal_error_that_hides_the_cause() {
        let err = blocking::<(), Error>(|| panic!("boom")).await.unwrap_err();
        assert_eq!(err.kind(), ErrorKind::Internal);
        assert_eq!(err.code(), "internal");
        assert_eq!(err.to_string(), "internal error");

        let response = ApiError::from(err).into_response();
        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
    }
}
