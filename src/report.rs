//! The error `main` returns: any error, printed with the errors that caused it.

use std::{error::Error, fmt};

pub type Result<T, E = Report> = std::result::Result<T, E>;

/// Not itself an `Error`, so that every `Error` converts into it with `?`.
pub struct Report(Box<dyn Error + Send + Sync>);

impl Report {
    pub fn msg(message: impl fmt::Display) -> Self {
        Self(message.to_string().into())
    }
}

impl<E: Error + Send + Sync + 'static> From<E> for Report {
    fn from(error: E) -> Self {
        Self(Box::new(error))
    }
}

impl fmt::Display for Report {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)?;
        let mut cause = self.0.source();
        while let Some(error) = cause {
            write!(f, "\n  caused by: {error}")?;
            cause = error.source();
        }
        Ok(())
    }
}

/// What a failing `main` prints, after "Error: ".
impl fmt::Debug for Report {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug)]
    struct Layer(&'static str, Option<Box<Self>>);

    impl fmt::Display for Layer {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str(self.0)
        }
    }

    impl Error for Layer {
        fn source(&self) -> Option<&(dyn Error + 'static)> {
            self.1.as_deref().map(|e| e as _)
        }
    }

    #[test]
    fn a_message_prints_as_given() {
        assert_eq!(format!("{:?}", Report::msg("vi exited with 1")), "vi exited with 1");
    }

    #[test]
    fn an_error_prints_with_every_cause_in_order() {
        let error = Layer(
            "can't open the library",
            Some(Box::new(Layer("database locked", Some(Box::new(Layer("busy", None)))))),
        );
        let report = Report::from(error);
        assert_eq!(format!("{report:?}"), "can't open the library\n  caused by: database locked\n  caused by: busy");
    }

    #[test]
    fn question_mark_converts_any_error() {
        fn fails() -> Result<()> {
            let _: u8 = "300".parse()?;
            Ok(())
        }
        assert_eq!(fails().unwrap_err().to_string(), "number too large to fit in target type");
    }
}
