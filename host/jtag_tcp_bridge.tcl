# Quartus Prime System Console TCP <-> JTAG-to-Avalon-MM UART Bridge
#
# Run from terminal:
#   C:/altera_pro/25.1.1/syscon/bin/system-console.exe --cli --script=code/host/jtag_tcp_bridge.tcl
# Or inside System Console GUI:
#   source code/host/jtag_tcp_bridge.tcl

set tcp_port 5555
if {[info exists ::env(JTAG_BRIDGE_PORT)] && ($::env(JTAG_BRIDGE_PORT) ne "")} {
    set tcp_port $::env(JTAG_BRIDGE_PORT)
}

set ADDR_TX_BASE 0x0000
set ADDR_STATUS  0x8000
set ADDR_MAGIC   0x8004
set ADDR_CTRL    0x8008
set ADDR_RX_BASE 0x9000
set EXPECTED_MAGIC 0x5A444A54
set MAX_TX_BATCH 1100

set master_paths [get_service_paths master]
if {[llength $master_paths] == 0} {
    puts stderr "\[ERROR\] No JTAG Master service found."
    puts stderr "        Make sure the FPGA board is programmed with the JTAG bridge .sof"
    puts stderr "        and close Quartus Programmer if it is still holding the USB-Blaster."
    exit 1
}

set mpath [lindex $master_paths 0]
puts "\[JTAG-BRIDGE\] Claiming master: $mpath"
if {[catch {set jtag_master [claim_service master $mpath "zd_jtag_uart"]} err]} {
    puts stderr "\[ERROR\] Failed to claim master service: $err"
    puts stderr "        Close Quartus Programmer or other JTAG tools and retry."
    exit 1
}

set magic_raw [master_read_32 $jtag_master $ADDR_MAGIC 1]
set magic_val [expr {[lindex $magic_raw 0]}]
if {$magic_val != $EXPECTED_MAGIC} {
    puts stderr [format "\[ERROR\] Unexpected bridge ID 0x%08X (expected 0x%08X)." $magic_val $EXPECTED_MAGIC]
    close_service master $jtag_master
    exit 1
}
puts [format "\[JTAG-BRIDGE\] Bridge verified (MAGIC=0x%08X)." $magic_val]

# Reset bridge TX/RX FIFOs on startup
master_write_32 $jtag_master $ADDR_CTRL 1

set client_sock ""
set tx_queue [list]
set tx_flush_pending 0
set rx_poll_pending 0

proc close_client {} {
    global client_sock tx_queue tx_flush_pending rx_poll_pending
    if {$client_sock ne ""} {
        puts "\[JTAG-BRIDGE\] Client disconnected."
        catch {close $client_sock}
        set client_sock ""
    }
    set tx_queue [list]
    set tx_flush_pending 0
    set rx_poll_pending 0
}

proc read_status_and_drain_rx {} {
    global jtag_master client_sock ADDR_STATUS ADDR_RX_BASE
    if {$client_sock eq ""} {
        return 0
    }
    if {[catch {set st_raw [master_read_32 $jtag_master $ADDR_STATUS 1]} err]} {
        puts stderr "\[ERROR\] JTAG status read failed: $err"
        close_client
        return 0
    }
    set st_val  [expr {[lindex $st_raw 0]}]
    set tx_free [expr {($st_val >> 16) & 0xFFFF}]
    set rx_cnt  [expr {($st_val >> 8) & 0xFF}]

    if {$rx_cnt > 0} {
        if {[catch {set rx_words [master_read_32 $jtag_master $ADDR_RX_BASE $rx_cnt]} err]} {
            puts stderr "\[ERROR\] JTAG RX read failed: $err"
            close_client
            return $tx_free
        }
        set out_bytes [list]
        foreach w $rx_words {
            set v [expr {$w}]
            if {$v & 0x100} {
                lappend out_bytes [expr {$v & 0xFF}]
            }
        }
        if {[llength $out_bytes] > 0} {
            set pkt [binary format c* $out_bytes]
            if {[catch {puts -nonewline $client_sock $pkt; flush $client_sock} err]} {
                close_client
                return 0
            }
        }
    }
    return $tx_free
}

proc schedule_tx_flush {} {
    global tx_flush_pending
    if {!$tx_flush_pending} {
        set tx_flush_pending 1
        after 5 flush_tx
    }
}

proc flush_tx {} {
    global jtag_master client_sock tx_queue tx_flush_pending ADDR_TX_BASE MAX_TX_BATCH
    set tx_flush_pending 0
    if {$client_sock eq "" || [llength $tx_queue] == 0} {
        return
    }

    set tx_free [read_status_and_drain_rx]
    if {$client_sock eq ""} {
        return
    }

    if {$tx_free > 0 && [llength $tx_queue] > 0} {
        set n [llength $tx_queue]
        if {$tx_free < $n} { set n $tx_free }
        if {$MAX_TX_BATCH < $n} { set n $MAX_TX_BATCH }

        set batch [lrange $tx_queue 0 [expr {$n - 1}]]
        set tx_queue [lrange $tx_queue $n end]

        if {[catch {master_write_32 $jtag_master $ADDR_TX_BASE $batch} err]} {
            puts stderr "\[ERROR\] JTAG TX write failed: $err"
            close_client
            return
        }
    }

    if {[llength $tx_queue] > 0} {
        schedule_tx_flush
    } else {
        read_status_and_drain_rx
    }
}

proc poll_rx_loop {} {
    global client_sock rx_poll_pending
    set rx_poll_pending 0
    if {$client_sock eq ""} {
        return
    }
    read_status_and_drain_rx
    if {$client_sock ne ""} {
        set rx_poll_pending 1
        after 5 poll_rx_loop
    }
}

proc on_tcp_readable {sock} {
    global client_sock tx_queue
    if {$sock ne $client_sock} {
        catch {close $sock}
        return
    }
    if {[eof $sock]} {
        close_client
        return
    }
    if {[catch {set chunk [read $sock 4096]} err]} {
        close_client
        return
    }
    if {[string length $chunk] == 0} {
        if {[eof $sock]} {
            close_client
        }
        return
    }
    binary scan $chunk cu* bytes
    lappend tx_queue {*}$bytes
    flush_tx
}

proc accept_client {sock addr port} {
    global jtag_master client_sock rx_poll_pending ADDR_CTRL
    if {$client_sock ne ""} {
        close_client
    }
    puts "\[JTAG-BRIDGE\] Client connected from ${addr}:${port}"
    catch {master_write_32 $jtag_master $ADDR_CTRL 1}
    fconfigure $sock -translation binary -buffering none -blocking 0
    set client_sock $sock
    fileevent $sock readable [list on_tcp_readable $sock]
    if {!$rx_poll_pending} {
        set rx_poll_pending 1
        after 5 poll_rx_loop
    }
}

if {[catch {socket -server accept_client -myaddr 127.0.0.1 $tcp_port} srv_sock]} {
    puts stderr "\[ERROR\] Could not listen on 127.0.0.1:${tcp_port}: $srv_sock"
    close_service master $jtag_master
    exit 1
}

puts "\[JTAG-BRIDGE\] Listening on 127.0.0.1:${tcp_port} (Ctrl+C to quit)..."
puts "\[JTAG-BRIDGE\] Example: python code/host/mnist_uart_host.py --jtag --ping --load-weights --test-hex"
vwait forever
