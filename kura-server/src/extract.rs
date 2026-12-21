use std::time::Duration;

use axum::{
    extract::{FromRequest, FromRequestParts, Request},
    http::{StatusCode, request::Parts},
};
use serde::de::DeserializeOwned;

use crate::error::ApiError;

const INVALID_REQUEST: &str = "invalid_request";
const BODY_WITHIN: Duration = Duration::from_secs(30);

async fn arrived<T>(within: Duration, body: impl Future<Output = T>) -> Result<T, ApiError> {
    let late = |_| rejected(StatusCode::REQUEST_TIMEOUT, "the rest of the request never arrived".to_owned());
    tokio::time::timeout(within, body).await.map_err(late)
}

fn rejected(status: StatusCode, message: String) -> ApiError {
    ApiError::request(status, INVALID_REQUEST, message)
}

pub(crate) struct Json<T>(pub T);

impl<T: DeserializeOwned, S: Send + Sync> FromRequest<S> for Json<T> {
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, ApiError> {
        match arrived(BODY_WITHIN, axum::Json::<T>::from_request(req, state)).await? {
            Ok(axum::Json(value)) => Ok(Self(value)),
            Err(r) => Err(rejected(r.status(), r.body_text())),
        }
    }
}

pub(crate) struct BadRequestJson<T>(pub T);

impl<T: DeserializeOwned, S: Send + Sync> FromRequest<S> for BadRequestJson<T> {
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, ApiError> {
        match arrived(BODY_WITHIN, axum::Json::<T>::from_request(req, state)).await? {
            Ok(axum::Json(value)) => Ok(Self(value)),
            Err(r) => Err(rejected(StatusCode::BAD_REQUEST, r.body_text())),
        }
    }
}

pub(crate) struct Query<T>(pub T);

impl<T: DeserializeOwned, S: Send + Sync> FromRequestParts<S> for Query<T> {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, ApiError> {
        match axum::extract::Query::<T>::from_request_parts(parts, state).await {
            Ok(axum::extract::Query(value)) => Ok(Self(value)),
            Err(r) => Err(rejected(r.status(), r.body_text())),
        }
    }
}

pub(crate) struct Path<T>(pub T);

impl<T: DeserializeOwned + Send, S: Send + Sync> FromRequestParts<S> for Path<T> {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, ApiError> {
        match axum::extract::Path::<T>::from_request_parts(parts, state).await {
            Ok(axum::extract::Path(value)) => Ok(Self(value)),
            Err(r) => Err(rejected(r.status(), r.body_text())),
        }
    }
}

pub(crate) async fn no_route() -> ApiError {
    ApiError::request(StatusCode::NOT_FOUND, "no_route", "no such endpoint")
}

pub(crate) async fn wrong_method() -> ApiError {
    ApiError::request(StatusCode::METHOD_NOT_ALLOWED, "method_not_allowed", "this endpoint doesn't take that method")
}

#[cfg(test)]
mod tests {
    use futures::StreamExt;

    use super::*;

    #[tokio::test]
    async fn a_body_that_stops_arriving_is_a_timeout() {
        let begun = futures::stream::iter([Ok::<_, std::io::Error>("{\"tag\"")]).chain(futures::stream::pending());
        let request = Request::builder().header("content-type", "application/json");
        let request = request.body(axum::body::Body::from_stream(begun)).unwrap();
        let read = axum::Json::<serde_json::Value>::from_request(request, &());
        let Err(ApiError::Request { status, .. }) = arrived(Duration::from_millis(10), read).await else {
            panic!("waited for a body that never ends")
        };
        assert_eq!(status, StatusCode::REQUEST_TIMEOUT);
    }
}
