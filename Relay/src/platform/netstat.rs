//! `netstat -a -n -o`: one socket per line, as `<proto> <local> <foreign> [<state>] <pid>`.
//! A TCP socket that listens has no peer, so its foreign address is `0.0.0.0:0` or `[::]:0`.
//! That is how a listening socket is told here, not by its state, which Windows prints in the
//! system's language (`LISTENING`, `ABHÖREN`). An IPv6 address is in brackets. The tool lists
//! every user's sockets with their process ids: whose a process is, is read apart.

/// The TCP sockets listening on `port`: each one's local address and process id.
fn listening(output: &str, port: u16) -> impl Iterator<Item = (&str, u32)> {
    output.lines().filter_map(move |l| {
        let fields: Vec<&str> = l.split_ascii_whitespace().collect();
        let [proto, local, foreign, .., pid] = fields.as_slice() else { return None };
        if !proto.eq_ignore_ascii_case("TCP") || !["0.0.0.0:0", "[::]:0"].contains(foreign) {
            return None;
        }
        let (host, at) = local.rsplit_once(':')?;
        let pid = pid.parse::<u32>().ok().filter(|p| *p > 0)?;
        (at.parse::<u16>().ok()? == port).then_some((host, pid))
    })
}

/// The first process that listens on TCP `port`, on any address.
pub fn pid(output: &str, port: u16) -> Option<u32> {
    listening(output, port).map(|(_, pid)| pid).next()
}

/// Every socket listening on `port` that a connection to the loopback reaches (on the
/// loopback address, or on every address): its process, and whether it is an IPv6 socket.
/// Windows keeps IPv6 sockets to IPv6 alone, so `[::]` reaches `::1` and not `127.0.0.1`.
pub fn sockets(output: &str, port: u16) -> Vec<(u32, bool)> {
    listening(output, port)
        .filter_map(|(host, pid)| match host {
            "127.0.0.1" | "0.0.0.0" => Some((pid, false)),
            "[::1]" | "[::]" => Some((pid, true)),
            _ => None,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const PRINTED: &str = "
Active Connections

  Proto  Local Address          Foreign Address        State           PID
  TCP    0.0.0.0:135            0.0.0.0:0              LISTENING       1004
  TCP    127.0.0.1:3000         0.0.0.0:0              LISTENING       4242
  TCP    192.168.1.5:3000       0.0.0.0:0              LISTENING       77
  TCP    127.0.0.1:3000         127.0.0.1:50001        ESTABLISHED     4242
  TCP    127.0.0.1:50001        127.0.0.1:3000         ESTABLISHED     900
  TCP    [::]:3000              [::]:0                 LISTENING       4243
  TCP    [::1]:3000             [::]:0                 LISTENING       4244
  TCP    [fe80::1%7]:3000       [::]:0                 LISTENING       78
  UDP    0.0.0.0:3000           *:*                                    555
";

    #[test]
    fn the_listening_sockets_of_a_port_are_read_from_what_netstat_prints() {
        assert_eq!(pid(PRINTED, 3000), Some(4242));
        assert_eq!(pid(PRINTED, 135), Some(1004));
        // A connection's own port and a UDP socket are not listeners.
        assert_eq!(pid(PRINTED, 50001), None);
        assert_eq!(sockets(PRINTED, 3000), [(4242, false), (4243, true), (4244, true)]);
        assert_eq!(sockets(PRINTED, 135), [(1004, false)]);
        assert_eq!(sockets(PRINTED, 8080), []);
        // The state is in the system's language: it is not what is read.
        let german = "  TCP    127.0.0.1:3000         0.0.0.0:0              ABHÖREN         4242\n";
        assert_eq!(pid(german, 3000), Some(4242));
        for none in ["", "garbage\n", "  TCP    127.0.0.1:3000  0.0.0.0:0  LISTENING  0\n", "  TCP    127.0.0.1:3000  0.0.0.0:0  LISTENING  x\n", "  TCP    127.0.0.1:x  0.0.0.0:0  LISTENING  5\n"] {
            assert_eq!(pid(none, 3000), None, "{none:?}");
            assert_eq!(sockets(none, 3000), [], "{none:?}");
        }
    }
}
