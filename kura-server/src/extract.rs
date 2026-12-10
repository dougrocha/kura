use axum::{
    extract::{FromRequest, FromRequestParts, Request},
    http::{StatusCode, request::Parts},
};
use serde::de::DeserializeOwned;

use crate::error::ApiError;

const INVALID_REQUEST: &str = "invalid_request";

fn rejected(status: StatusCode, message: String) -> ApiError {
    ApiError::request(status, INVALID_REQUEST, message)
}

pub(crate) struct Json<T>(pub T);

impl<T: DeserializeOwned, S: Send + Sync> FromRequest<S> for Json<T> {
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, ApiError> {
        match axum::Json::<T>::from_request(req, state).await {
            Ok(axum::Json(value)) => Ok(Self(value)),
            Err(r) => Err(rejected(r.status(), r.body_text())),
        }
    }
}

pub(crate) struct BadRequestJson<T>(pub T);

impl<T: DeserializeOwned, S: Send + Sync> FromRequest<S> for BadRequestJson<T> {
    type Rejection = ApiError;

    async fn from_request(req: Request, state: &S) -> Result<Self, ApiError> {
        match axum::Json::<T>::from_request(req, state).await {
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
