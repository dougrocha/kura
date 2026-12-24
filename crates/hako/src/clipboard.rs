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
    use std::{
        io::{Read, Write},
        path::Path,
        process::{Command, Stdio},
    };

    use super::{Clipboard, ClipboardError};
    use crate::mime_type::MimeType;

    // An image goes on as its data and as a file URL: apps that paste pictures take the data;
    // Messages, Slack and Discord attach the file, which keeps GIFs animated.
    const WRITE: &str = r#"use framework "AppKit"
on run argv
    set ca to current application
    set theItem to ca's NSPasteboardItem's new()
    if item 2 of argv is "text" then
        theItem's setString:(item 3 of argv) forType:"public.utf8-plain-text"
    else
        set {thePath, theType} to items 3 thru 4 of argv
        set theData to ca's NSData's dataWithContentsOfFile:thePath
        if theData is missing value then error "can't read " & thePath
        theItem's setData:theData forType:theType
        theItem's setString:((ca's NSURL's fileURLWithPath:thePath)'s absoluteString()) forType:"public.file-url"
    end if
    if item 1 of argv is "" then
        set board to ca's NSPasteboard's generalPasteboard()
    else
        set board to ca's NSPasteboard's pasteboardWithName:(item 1 of argv)
    end if
    board's clearContents()
    if not (board's writeObjects:{theItem}) then error "the pasteboard refused the item"
end run"#;

    pub(super) struct MacClipboard {
        pasteboard: String,
    }

    impl MacClipboard {
        pub(super) fn general() -> Self {
            Self { pasteboard: String::new() }
        }

        #[cfg(test)]
        fn named(name: &str) -> Self {
            Self { pasteboard: name.to_owned() }
        }

        fn run(&self, args: &[&str]) -> Result<(), ClipboardError> {
            let mut child = Command::new("osascript")
                .arg("-")
                .arg(&self.pasteboard)
                .args(args)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .spawn()?;
            child.stdin.take().expect("stdin is piped").write_all(WRITE.as_bytes())?;
            let output = child.wait_with_output()?;
            if output.status.success() {
                Ok(())
            } else {
                Err(ClipboardError::Command(String::from_utf8_lossy(&output.stderr).trim().to_owned()))
            }
        }
    }

    impl Clipboard for MacClipboard {
        fn write(&self, text: &str) -> Result<(), ClipboardError> {
            self.run(&["text", text])
        }

        fn write_image(&self, path: &Path) -> Result<(), ClipboardError> {
            let path = path.canonicalize()?;
            let mut head = [0; 12];
            let read = std::fs::File::open(&path)?.read(&mut head)?;
            let type_id = match MimeType::from_bytes(&head[..read])? {
                MimeType::Png => "public.png",
                MimeType::Jpeg => "public.jpeg",
                MimeType::Gif => "com.compuserve.gif",
                MimeType::WebP => "org.webmproject.webp",
            };
            let path = path.to_str().ok_or(ClipboardError::NonUtf8Path)?;
            self.run(&["image", path, type_id])
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn read_back(name: &str) -> String {
            let script = r#"use framework "AppKit"
on run {theName}
    set board to current application's NSPasteboard's pasteboardWithName:theName
    set theTypes to (board's types()) as list
    set theURL to board's stringForType:"public.file-url"
    set theText to board's stringForType:"public.utf8-plain-text"
    set theData to board's dataForType:"com.compuserve.gif"
    set theLength to 0
    if theData is not missing value then set theLength to theData's |length|()
    board's releaseGlobally()
    set AppleScript's text item delimiters to ","
    return (theTypes as text) & linefeed & (theURL as text) & linefeed & (theText as text) & linefeed & theLength
end run"#;
            let output = Command::new("osascript").arg("-e").arg(script).arg(name).output().unwrap();
            assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
            String::from_utf8(output.stdout).unwrap()
        }

        fn unique(label: &str) -> String {
            format!("hako-test-{label}-{}", std::process::id())
        }

        #[test]
        fn writes_image_data_and_file_url() {
            let dir = std::env::temp_dir().join(unique("dir"));
            std::fs::create_dir_all(&dir).unwrap();
            let gif = dir.join("cat jam.gif");
            let bytes: &[u8] = b"GIF89a\x01\x00\x01\x00\x80\x00\x00\xff\xff\xff\x00\x00\x00!\xf9\x04\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;";
            std::fs::write(&gif, bytes).unwrap();

            let name = unique("image");
            MacClipboard::named(&name).write_image(&gif).unwrap();
            let back = read_back(&name);
            std::fs::remove_dir_all(&dir).unwrap();

            let mut lines = back.lines();
            let types = lines.next().unwrap();
            assert!(types.contains("com.compuserve.gif"), "{types}");
            assert!(types.contains("public.file-url"), "{types}");
            assert!(lines.next().unwrap().ends_with("/cat%20jam.gif"));
            assert_eq!(lines.nth(1), Some(bytes.len().to_string().as_str()), "the whole file is on the pasteboard");
        }

        #[test]
        fn writes_text() {
            let name = unique("text");
            MacClipboard::named(&name).write("hello, kura").unwrap();
            assert_eq!(read_back(&name).lines().nth(2), Some("hello, kura"));
        }

        #[test]
        fn rejects_files_that_are_not_images() {
            let file = std::env::temp_dir().join(unique("notes")).with_extension("txt");
            std::fs::write(&file, "not an image").unwrap();
            let result = MacClipboard::named(&unique("bad")).write_image(&file);
            std::fs::remove_file(&file).unwrap();
            assert!(matches!(result, Err(ClipboardError::MimeType(_))));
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
    #[error("the file's path isn't valid UTF-8")]
    NonUtf8Path,
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
