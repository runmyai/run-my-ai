//! What a Windows console sends, turned back into what the program wrote. The console draws its screen for a terminal
//! ("go to row 4, column 9") where a Unix terminal passes the program's own bytes on: blank lines, line starts and the
//! column gaps arrive as jumps. Jumps down and along the current line become line ends, `\r` and text again; what
//! goes back up the screen stays the code it is, so a terminal of the same size still shows the same.

pub struct ConsoleText {
    rows: usize,
    cols: usize,
    /// The cursor, from 0. `col == cols`: the line is full, the next character goes on in the row below.
    row: usize,
    col: usize,
    /// The furthest row written to: everything below is still empty.
    last_row: usize,
    /// What stands in the cursor's row (the second half of a wide character is `\0`); None in a row gone back to.
    line: Option<Vec<char>>,
    /// The start of a code or character whose rest has not come yet.
    pending: Vec<u8>,
    out: Vec<u8>,
}

fn width(c: char) -> usize {
    match c as u32 {
        0x0300..=0x036f | 0x200b..=0x200f | 0xfe00..=0xfe0f => 0,
        0x1100..=0x115f
        | 0x2e80..=0x303e
        | 0x3041..=0xa4cf
        | 0xac00..=0xd7a3
        | 0xf900..=0xfaff
        | 0xfe30..=0xfe6f
        | 0xff00..=0xff60
        | 0xffe0..=0xffe6
        | 0x1f300..=0x1f64f
        | 0x1f680..=0x1f6ff
        | 0x1f900..=0x1f9ff
        | 0x20000..=0x3fffd => 2,
        _ => 1,
    }
}

impl ConsoleText {
    pub fn new(rows: u16, cols: u16) -> ConsoleText {
        ConsoleText {
            rows: rows.max(1) as usize,
            cols: cols.max(1) as usize,
            row: 0,
            col: 0,
            last_row: 0,
            line: Some(Vec::new()),
            pending: Vec::new(),
            out: Vec::new(),
        }
    }

    pub fn resize(&mut self, rows: u16, cols: u16) {
        (self.rows, self.cols) = (rows.max(1) as usize, cols.max(1) as usize);
        self.row = self.row.min(self.rows - 1);
    }

    pub fn feed(&mut self, chunk: &[u8]) -> Vec<u8> {
        let mut bytes = std::mem::take(&mut self.pending);
        bytes.extend_from_slice(chunk);
        let mut i = 0;
        while i < bytes.len() {
            match self.take(&bytes[i..]) {
                Some(n) => i += n,
                None => {
                    self.pending = bytes.split_off(i);
                    break;
                }
            }
        }
        std::mem::take(&mut self.out)
    }

    /// One character or code from the start of [bytes]: how long it is, or None when its end is still missing.
    fn take(&mut self, bytes: &[u8]) -> Option<usize> {
        match bytes[0] {
            b'\r' => {
                self.out.push(b'\r');
                self.col = 0;
                Some(1)
            }
            b'\n' => {
                self.down();
                Some(1)
            }
            8 => {
                self.out.push(8);
                self.col = self.col.min(self.cols - 1).saturating_sub(1);
                Some(1)
            }
            0x1b => self.code(bytes),
            byte if byte < 0x20 => {
                self.out.push(byte);
                Some(1)
            }
            byte => {
                let n = match byte {
                    0xf0.. => 4,
                    0xe0.. => 3,
                    0xc0.. => 2,
                    _ => 1,
                };
                if bytes.len() < n {
                    return None;
                }
                match std::str::from_utf8(&bytes[..n]) {
                    Ok(text) => self.put(text.chars().next().unwrap_or(' ')),
                    Err(_) => {
                        self.out.push(byte);
                        return Some(1);
                    }
                }
                Some(n)
            }
        }
    }

    /// A line end written out, and the cursor in the next row (at the bottom the screen moves up instead).
    fn down(&mut self) {
        self.out.push(b'\n');
        self.next_row();
    }

    fn next_row(&mut self) {
        if self.row + 1 < self.rows {
            self.row += 1;
        }
        let fresh = self.row > self.last_row || self.row + 1 == self.rows;
        self.last_row = self.last_row.max(self.row);
        self.line = fresh.then(Vec::new);
    }

    fn put(&mut self, c: char) {
        let wide = width(c);
        if self.col + wide > self.cols {
            // Full: the terminal goes on in the row below by itself, the program wrote no line end.
            self.next_row();
            self.col = 0;
        }
        self.out.extend_from_slice(c.encode_utf8(&mut [0; 4]).as_bytes());
        if let Some(line) = self.line.as_mut().filter(|_| wide > 0) {
            line.resize(line.len().max(self.col + wide), ' ');
            line[self.col] = c;
            if wide == 2 {
                line[self.col + 1] = '\0';
            }
        }
        self.col += wide;
    }

    /// Writes what already stands in the row (spaces where nothing does) up to [col].
    fn along(&mut self, col: usize) {
        while self.col < col {
            let c = self.line.as_ref().and_then(|line| line.get(self.col)).copied().unwrap_or(' ');
            if c == '\0' {
                self.col += 1;
            } else {
                self.put(c);
            }
        }
    }

    fn go(&mut self, row: usize, col: usize, code: &[u8]) {
        let (row, col) = (row.min(self.rows - 1), col.min(self.cols - 1));
        if row < self.row || self.line.is_none() || (row > self.row && self.row < self.last_row) {
            self.out.extend_from_slice(code);
            if row != self.row {
                self.line = (row > self.last_row).then(Vec::new);
                self.last_row = self.last_row.max(row);
            }
            (self.row, self.col) = (row, col);
            return;
        }
        if row > self.row {
            while self.row < row {
                self.out.push(b'\r');
                self.down();
            }
            self.col = 0;
        } else if col < self.col {
            self.out.push(b'\r');
            self.col = 0;
        }
        self.along(col);
    }

    fn code(&mut self, bytes: &[u8]) -> Option<usize> {
        match *bytes.get(1)? {
            // The window's title: the console sends one for every program.
            b']' => {
                let bell = bytes.iter().position(|b| *b == 7).map(|n| n + 1);
                let end = bytes.windows(2).skip(1).position(|w| w == b"\x1b\\").map(|n| n + 3);
                match (bell, end) {
                    (Some(a), Some(b)) => Some(a.min(b)),
                    (a, b) => a.or(b),
                }
            }
            b'[' => {
                let n = bytes[2..].iter().position(|b| (0x40..0x7f).contains(b))? + 3;
                let code = &bytes[..n];
                let inner = std::str::from_utf8(&code[2..n - 1]).unwrap_or("");
                let mut numbers = inner.split(';').map(|v| v.parse::<usize>().ok().filter(|v| *v > 0).unwrap_or(1));
                let first = numbers.next().unwrap_or(1);
                match code[n - 1] {
                    b'H' | b'f' => self.go(first - 1, numbers.next().unwrap_or(1) - 1, code),
                    b'G' => self.go(self.row, first - 1, code),
                    b'd' => self.go(first - 1, self.col, code),
                    b'C' => self.go(self.row, self.col + first, code),
                    b'A' => self.go(self.row.saturating_sub(first), self.col, code),
                    b'B' => self.go(self.row + first, self.col, code),
                    b'D' => self.go(self.row, self.col.min(self.cols - 1).saturating_sub(first), code),
                    // The cursor shown and hidden around every drawing, and the console's own questions and wishes.
                    b'h' | b'l' if matches!(inner, "?25" | "?9001" | "?1004") => {}
                    b'c' | b'n' => {}
                    b'J' if self.last_row == 0 && self.line.as_ref().is_some_and(Vec::is_empty) => {}
                    b'm' if self.out.is_empty() && self.last_row == 0 && self.line.as_ref().is_some_and(Vec::is_empty) && matches!(inner, "" | "0") => {}
                    b'X' | b'K' => {
                        // Cleared from here on: only a row gone back to needs telling.
                        let len = if code[n - 1] == b'X' { first } else { self.cols };
                        match self.line.as_mut() {
                            Some(line) if code[n - 1] == b'X' || matches!(inner, "" | "0") => {
                                let col = self.col;
                                line.iter_mut().skip(col).take(len).for_each(|c| *c = ' ');
                                while line.len() > col && line.last() == Some(&' ') {
                                    line.pop();
                                }
                                self.out.extend_from_slice(code);
                            }
                            _ => self.out.extend_from_slice(code),
                        }
                    }
                    _ => self.out.extend_from_slice(code),
                }
                Some(n)
            }
            _ => {
                self.out.extend_from_slice(&bytes[..2]);
                Some(2)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(input: &str) -> String {
        let whole = String::from_utf8(ConsoleText::new(30, 120).feed(input.as_bytes())).unwrap();
        // Cut anywhere, the result is the same.
        let mut console = ConsoleText::new(30, 120);
        let pieces: Vec<u8> = input.bytes().flat_map(|b| console.feed(&[b])).collect();
        assert_eq!(String::from_utf8(pieces).unwrap().replace("\x1b[m", ""), whole.replace("\x1b[m", ""));
        whole
    }

    const START: &str = "\x1b[?9001h\x1b[?1004h\x1b[?25l\x1b[2J\x1b[m\x1b[H";

    #[test]
    fn jumps_become_line_ends_and_spaces() {
        assert_eq!(
            text(&format!("{START}first\r\n\x1b]0;C:/bash.exe\x07\x1b[?25h\x1b[?25l\x1b[4;1H   indented\x1b[5;9HTab\r\nend\r\n")),
            "first\r\n\r\n\r\n   indented\r\n        Tab\r\nend\r\n"
        );
    }

    #[test]
    fn a_line_written_over_starts_with_a_carriage_return() {
        assert_eq!(text(&format!("{START}py 0\x1b[?25h\x1b[?25l\x1b[Hpy 1\x1b[?25h\r\nend")), "py 0\rpy 1\r\nend");
        assert_eq!(text("50 %\x1b[1;1H51"), "50 %\r51");
        assert_eq!(text("ab cd\x1b[1;4Hxy"), "ab cd\rab xy");
    }

    #[test]
    fn a_full_line_goes_on_without_a_line_end() {
        let long = "x".repeat(300);
        // (300 characters fill 2 rows and half of the third: the next text is drawn in row 5)
        assert_eq!(text(&format!("{long}\x1b[5;1Hnext")), format!("{long}\r\n\r\nnext"));
        assert_eq!(text(&format!("{}\r\nnext", "語".repeat(60))), format!("{}\r\nnext", "語".repeat(60)));
    }

    #[test]
    fn at_the_bottom_the_screen_moves_on() {
        let lines: String = (0..100).map(|i| format!("{i}\r\n")).collect();
        assert_eq!(text(&format!("{lines}\x1b[30;3Hin\x1b[1;1Htop")), format!("{lines}  in\x1b[1;1Htop"));
    }

    #[test]
    fn colours_stay() {
        assert_eq!(text(&format!("{START}\x1b[32mok\x1b[m\r\n")), "\x1b[32mok\x1b[m\r\n");
    }
}
