use std::path::Path;

use crate::mime_type::MimeTypeError;

pub trait Clipboard {
    fn write(&self, text: &str) -> Result<(), ClipboardError>;
    fn write_image(&self, path: &Path) -> Result<(), ClipboardError>;
}

pub fn clipboard() -> Result<Box<dyn Clipboard>, ClipboardError> {
    #[cfg(target_os = "macos")]
    {
        Ok(Box::new(macos::MacClipboard::general()))
    }

    #[cfg(target_os = "linux")]
    {
        if std::env::var("WAYLAND_DISPLAY").is_ok() {
            Ok(Box::new(wayland::WaylandClipboard))
        } else {
            Err(ClipboardError::UnsupportedPlatform)
        }
    }

    #[cfg(windows)]
    {
        Ok(Box::new(windows::WindowsClipboard))
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    {
        Err(ClipboardError::UnsupportedPlatform)
    }
}

#[cfg(windows)]
mod windows {
    use std::{io::Read, os::windows::ffi::OsStrExt, path::Path};

    use windows_sys::Win32::{
        Foundation::{GlobalFree, HANDLE},
        System::{
            DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, RegisterClipboardFormatW, SetClipboardData},
            Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock},
            Ole::{CF_HDROP, CF_UNICODETEXT, DROPEFFECT_COPY},
        },
    };

    use super::{Clipboard, ClipboardError};
    use crate::mime_type::MimeType;

    const DROPFILES_LEN: u32 = 20;
    const VERBATIM: &str = r"\\?\";
    const VERBATIM_UNC: &str = r"\\?\UNC\";

    pub(super) struct WindowsClipboard;

    impl Clipboard for WindowsClipboard {
        fn write(&self, text: &str) -> Result<(), ClipboardError> {
            let wide: Vec<u16> = text.encode_utf16().chain([0]).collect();
            with_clipboard(|| set(u32::from(CF_UNICODETEXT), &le_bytes(&wide)))
        }

        fn write_image(&self, path: &Path) -> Result<(), ClipboardError> {
            let path = path.canonicalize()?;
            let mut head = [0; 12];
            let read = std::fs::File::open(&path)?.read(&mut head)?;
            let png = match MimeType::from_bytes(&head[..read])? {
                MimeType::Png => Some(std::fs::read(&path)?),
                MimeType::Jpeg | MimeType::Gif | MimeType::WebP => None,
            };
            let files = drop_files(&path);
            with_clipboard(|| {
                set(u32::from(CF_HDROP), &files)?;
                set(format("Preferred DropEffect"), &DROPEFFECT_COPY.to_le_bytes())?;
                match &png {
                    Some(png) => set(format("PNG"), png),
                    None => Ok(()),
                }
            })
        }
    }

    fn drop_files(path: &Path) -> Vec<u8> {
        let shown = path.to_string_lossy();
        let plain = match shown.strip_prefix(VERBATIM) {
            Some(rest) if !shown.starts_with(VERBATIM_UNC) => rest,
            _ => &shown,
        };
        let names: Vec<u16> = std::ffi::OsStr::new(plain).encode_wide().chain([0, 0]).collect();
        let mut out = Vec::new();
        out.extend_from_slice(&DROPFILES_LEN.to_le_bytes());
        out.extend_from_slice(&[0; 12]);
        out.extend_from_slice(&1u32.to_le_bytes());
        out.extend(le_bytes(&names));
        out
    }

    fn le_bytes(wide: &[u16]) -> Vec<u8> {
        wide.iter().flat_map(|unit| unit.to_le_bytes()).collect()
    }

    fn format(name: &str) -> u32 {
        let wide: Vec<u16> = name.encode_utf16().chain([0]).collect();
        unsafe { RegisterClipboardFormatW(wide.as_ptr()) }
    }

    fn with_clipboard(fill: impl FnOnce() -> Result<(), ClipboardError>) -> Result<(), ClipboardError> {
        if unsafe { OpenClipboard(std::ptr::null_mut()) } == 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        let filled =
            if unsafe { EmptyClipboard() } == 0 { Err(std::io::Error::last_os_error().into()) } else { fill() };
        unsafe { CloseClipboard() };
        filled
    }

    fn set(format: u32, bytes: &[u8]) -> Result<(), ClipboardError> {
        unsafe {
            let memory = GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1));
            if memory.is_null() {
                return Err(std::io::Error::last_os_error().into());
            }
            let target = GlobalLock(memory);
            if target.is_null() {
                let error = std::io::Error::last_os_error();
                GlobalFree(memory);
                return Err(error.into());
            }
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), target.cast::<u8>(), bytes.len());
            GlobalUnlock(memory);
            if SetClipboardData(format, memory as HANDLE).is_null() {
                let error = std::io::Error::last_os_error();
                GlobalFree(memory);
                return Err(error.into());
            }
        }
        Ok(())
    }

    #[cfg(test)]
    mod tests {
        use std::path::Path;

        fn names(bytes: &[u8]) -> String {
            assert_eq!(&bytes[..4], &20u32.to_le_bytes());
            assert_eq!(&bytes[16..20], &1u32.to_le_bytes());
            let wide: Vec<u16> = bytes[20..].chunks(2).map(|pair| u16::from_le_bytes([pair[0], pair[1]])).collect();
            String::from_utf16(&wide).unwrap()
        }

        #[test]
        fn lists_a_local_file_without_the_verbatim_prefix() {
            let bytes = super::drop_files(Path::new(r"\\?\C:\Users\me\Pictures\kura\cat jam.gif"));
            assert_eq!(names(&bytes), "C:\\Users\\me\\Pictures\\kura\\cat jam.gif\0\0");
        }

        #[test]
        fn keeps_a_network_path_verbatim() {
            let bytes = super::drop_files(Path::new(r"\\?\UNC\server\share\cat.gif"));
            assert_eq!(names(&bytes), "\\\\?\\UNC\\server\\share\\cat.gif\0\0");
        }
    }
}

#[cfg(target_os = "linux")]
mod wayland {
    use std::{
        io::Write,
        path::Path,
        process::{Command, Stdio},
    };

    use super::{Clipboard, ClipboardError};

    pub(super) struct WaylandClipboard;

    impl Clipboard for WaylandClipboard {
        fn write(&self, text: &str) -> Result<(), ClipboardError> {
            wl_copy(&[], text.as_bytes())
        }

        fn write_image(&self, path: &Path) -> Result<(), ClipboardError> {
            let uri = format!("file://{}\n", percent_encode_path(path));
            wl_copy(&["--type", "text/uri-list"], uri.as_bytes())
        }
    }

    /// wl-copy forks a daemon that serves the clipboard and exits once it has
    /// read its input, so waiting here is quick and leaves no zombie behind.
    /// Its stdout and stderr go nowhere: the daemon would inherit them, and a
    /// pipe would stay open as long as the clipboard holds this value.
    fn wl_copy(args: &[&str], data: &[u8]) -> Result<(), ClipboardError> {
        let mut child = Command::new("wl-copy")
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        child.stdin.take().expect("stdin is piped").write_all(data)?;
        let status = child.wait()?;
        if status.success() { Ok(()) } else { Err(ClipboardError::Command(format!("wl-copy {status}"))) }
    }

    fn percent_encode_path(path: &Path) -> String {
        use std::fmt::Write as _;
        use std::os::unix::ffi::OsStrExt;
        let mut out = String::new();
        for &byte in path.as_os_str().as_bytes() {
            if byte.is_ascii_alphanumeric() || b"-._~/".contains(&byte) {
                out.push(byte as char);
            } else {
                let _ = write!(out, "%{byte:02X}");
            }
        }
        out
    }

    #[cfg(test)]
    mod tests {
        #[test]
        fn percent_encodes_paths() {
            let path = std::path::Path::new("/home/sam/Pictures/kura/cat jam%1.gif");
            assert_eq!(super::percent_encode_path(path), "/home/sam/Pictures/kura/cat%20jam%251.gif");
        }
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use std::path::Path;

    use objc2::{
        rc::{Retained, autoreleasepool},
        runtime::ProtocolObject,
    };
    use objc2_app_kit::{NSPasteboard, NSPasteboardItem, NSPasteboardWriting};
    use objc2_foundation::{NSArray, NSData, NSString, NSURL};

    use super::{Clipboard, ClipboardError};
    use crate::mime_type::MimeType;

    pub(super) struct MacClipboard {
        pasteboard: Retained<NSPasteboard>,
    }

    impl MacClipboard {
        pub(super) fn general() -> Self {
            Self { pasteboard: NSPasteboard::generalPasteboard() }
        }

        fn replace_with(&self, item: Retained<NSPasteboardItem>) -> Result<(), ClipboardError> {
            self.pasteboard.clearContents();
            let items = NSArray::from_retained_slice(&[ProtocolObject::<dyn NSPasteboardWriting>::from_retained(item)]);
            accepted(self.pasteboard.writeObjects(&items))
        }
    }

    fn accepted(ok: bool) -> Result<(), ClipboardError> {
        if ok { Ok(()) } else { Err(ClipboardError::Refused) }
    }

    impl Clipboard for MacClipboard {
        fn write(&self, text: &str) -> Result<(), ClipboardError> {
            autoreleasepool(|_| {
                let item = NSPasteboardItem::new();
                accepted(
                    item.setString_forType(&NSString::from_str(text), &NSString::from_str("public.utf8-plain-text")),
                )?;
                self.replace_with(item)
            })
        }

        // An image goes on as its data and as a file URL: apps that paste pictures take the data;
        // Messages, Slack and Discord attach the file, which keeps GIFs animated.
        fn write_image(&self, path: &Path) -> Result<(), ClipboardError> {
            let path = path.canonicalize()?;
            let bytes = std::fs::read(&path)?;
            let type_id = match MimeType::from_bytes(&bytes)? {
                MimeType::Png => "public.png",
                MimeType::Jpeg => "public.jpeg",
                MimeType::Gif => "com.compuserve.gif",
                MimeType::WebP => "org.webmproject.webp",
            };
            let path = path.to_str().ok_or(ClipboardError::NonUtf8Path)?;
            autoreleasepool(|_| {
                let url = NSURL::fileURLWithPath(&NSString::from_str(path)).absoluteString();
                let url = url.ok_or(ClipboardError::Refused)?;
                let item = NSPasteboardItem::new();
                accepted(item.setData_forType(&NSData::with_bytes(&bytes), &NSString::from_str(type_id)))?;
                accepted(item.setString_forType(&url, &NSString::from_str("public.file-url")))?;
                self.replace_with(item)
            })
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        const TWO_FRAME_GIF: &[u8] = b"GIF89a\x01\x00\x01\x00\x80\x00\x00\xff\xff\xff\x00\x00\x00!\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00!\xf9\x04\x01\x0a\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00!\xf9\x04\x01\x0a\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02L\x01\x00;";

        struct PrivateClipboard(MacClipboard);

        impl PrivateClipboard {
            fn new() -> Self {
                Self(MacClipboard { pasteboard: NSPasteboard::pasteboardWithUniqueName() })
            }

            fn text(&self, type_id: &str) -> Option<String> {
                self.0.pasteboard.stringForType(&NSString::from_str(type_id)).map(|text| text.to_string())
            }

            fn data(&self, type_id: &str) -> Option<Vec<u8>> {
                self.0.pasteboard.dataForType(&NSString::from_str(type_id)).map(|data| data.to_vec())
            }

            fn items(&self) -> usize {
                self.0.pasteboard.pasteboardItems().map_or(0, |items| items.count())
            }
        }

        impl Drop for PrivateClipboard {
            fn drop(&mut self) {
                self.0.pasteboard.clearContents();
            }
        }

        fn temp_file(name: &str, bytes: &[u8]) -> tempfile::TempDir {
            let dir = tempfile::tempdir().unwrap();
            std::fs::write(dir.path().join(name), bytes).unwrap();
            dir
        }

        #[test]
        fn an_animated_gif_is_copied_whole_as_a_picture_and_as_its_file() {
            let dir = temp_file("cat jam é.gif", TWO_FRAME_GIF);
            let clipboard = PrivateClipboard::new();
            clipboard.0.write_image(&dir.path().join("cat jam é.gif")).unwrap();

            assert_eq!(clipboard.items(), 1, "one item, so an app pastes it once");
            assert_eq!(clipboard.data("com.compuserve.gif").as_deref(), Some(TWO_FRAME_GIF));
            let url = clipboard.text("public.file-url").unwrap();
            let file = NSURL::URLWithString(&NSString::from_str(&url)).unwrap().path().unwrap().to_string();
            assert_eq!(std::fs::read(file).unwrap(), TWO_FRAME_GIF);
        }

        #[test]
        fn each_image_type_is_named_for_the_apps_that_paste_it() {
            for (bytes, type_id) in [
                (&b"\x89PNG\r\n\x1a\n\0\0\0\0"[..], "public.png"),
                (b"\xff\xd8\xff\xe0\0\x10JFIF\0\x01", "public.jpeg"),
                (b"RIFF\0\0\0\0WEBP", "org.webmproject.webp"),
            ] {
                let dir = temp_file("meme", bytes);
                let clipboard = PrivateClipboard::new();
                clipboard.0.write_image(&dir.path().join("meme")).unwrap();
                assert_eq!(clipboard.data(type_id).as_deref(), Some(bytes), "{type_id}");
            }
        }

        #[test]
        fn a_copy_replaces_the_last_one_and_a_failed_copy_keeps_it() {
            let dir = temp_file("cat.gif", TWO_FRAME_GIF);
            std::fs::write(dir.path().join("notes.txt"), "not an image").unwrap();
            let clipboard = PrivateClipboard::new();
            clipboard.0.write_image(&dir.path().join("cat.gif")).unwrap();
            clipboard.0.write("hello, kura").unwrap();
            assert_eq!(clipboard.data("com.compuserve.gif"), None);

            let refused = clipboard.0.write_image(&dir.path().join("notes.txt"));
            assert!(matches!(refused, Err(ClipboardError::MimeType(_))));
            assert_eq!(clipboard.text("public.utf8-plain-text").as_deref(), Some("hello, kura"));
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ClipboardError {
    #[error(transparent)]
    MimeType(#[from] MimeTypeError),
    #[error("no supported clipboard backend for this platform")]
    UnsupportedPlatform,
    #[error("the clipboard command failed: {0}")]
    Command(String),
    #[error("the clipboard refused the copy")]
    Refused,
    #[error("the file's path isn't valid UTF-8")]
    NonUtf8Path,
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
