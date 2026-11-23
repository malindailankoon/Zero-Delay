#include "uart_proto.h"

/* -------------------------------------------------------------------------
 * CRC-8 (Poly 0x07, Init 0x00, MSB-first) via 16-Entry Nibble Table
 * ------------------------------------------------------------------------- */
static const uint8_t crc8_nib[16] = {
    0x00U, 0x07U, 0x0EU, 0x09U, 0x1CU, 0x1BU, 0x12U, 0x15U,
    0x38U, 0x3FU, 0x36U, 0x31U, 0x24U, 0x23U, 0x2AU, 0x2DU
};

static uint8_t crc8_update(uint8_t crc, uint8_t data) {
    crc ^= data;
    crc = (uint8_t)((crc << 4) ^ crc8_nib[crc >> 4]);
    crc = (uint8_t)((crc << 4) ^ crc8_nib[crc >> 4]);
    return crc;
}

static uint8_t crc8_update_word_le(uint8_t crc, uint32_t w) {
    crc = crc8_update(crc, (uint8_t)(w & 0xFFU));
    crc = crc8_update(crc, (uint8_t)((w >> 8) & 0xFFU));
    crc = crc8_update(crc, (uint8_t)((w >> 16) & 0xFFU));
    crc = crc8_update(crc, (uint8_t)((w >> 24) & 0xFFU));
    return crc;
}

/* -------------------------------------------------------------------------
 * SCR1 Hardware Timer Helpers (32-bit MMIO Accesses)
 * ------------------------------------------------------------------------- */
static uint64_t timer_now64(void) {
    uint32_t hi1;
    uint32_t lo;
    uint32_t hi2;
    do {
        hi1 = *TIMER_MTIMEHI;
        lo  = *TIMER_MTIMELO;
        hi2 = *TIMER_MTIMEHI;
    } while (hi1 != hi2);
    return ((uint64_t)hi1 << 32) | (uint64_t)lo;
}

static void timer_disarm(void) {
    *TIMER_MTIMECMPHI = 0xFFFFFFFFU;
    *TIMER_MTIMECMPLO = 0xFFFFFFFFU;
}

static void timer_arm_deadline(uint64_t deadline) {
    *TIMER_MTIMECMPHI = 0xFFFFFFFFU;
    *TIMER_MTIMECMPLO = (uint32_t)(deadline & 0xFFFFFFFFU);
    *TIMER_MTIMECMPHI = (uint32_t)(deadline >> 32);
}

/* -------------------------------------------------------------------------
 * AHB UART Drivers
 * ------------------------------------------------------------------------- */
static void uart_set_rx_thresh(uint32_t thresh) {
    *UART_CTRL = ((thresh & 0xFFU) << 8) | UART_CTRL_EN;
}

static void uart_clear_rx(void) {
    *UART_CTRL = (1U << 8) | UART_CTRL_EN | UART_CTRL_RX_CLR;
    (void)*UART_STATUS;
    (void)*UART_STATUS;
}

static void uart_putc(uint8_t b) {
    while ((*UART_STATUS & UART_ST_TX_FULL) != 0U) {
        /* Wait for space in 16-byte TX FIFO */
    }
    *UART_DATA = (uint32_t)b;
}

static void uart_drain_quiet(uint32_t quiet_cycles) {
    uart_clear_rx();
    uint64_t quiet_start = timer_now64();
    for (;;) {
        uint32_t st = *UART_STATUS;
        if ((UART_ST_RX_COUNT(st) != 0U) ||
            ((st & (UART_ST_RX_BUSY | UART_ST_RX_ERR)) != 0U)) {
            uart_clear_rx();
            quiet_start = timer_now64();
        } else if ((timer_now64() - quiet_start) >= (uint64_t)quiet_cycles) {
            break;
        }
    }
}

/* Return: 0 = threshold reached, 1 = UART RX error, 2 = deadline timeout */
static int uart_wait_bytes(uint32_t want, uint64_t deadline) {
    uint32_t thresh = (want > 32U) ? 32U : want;
    if (thresh == 0U) {
        return 0;
    }

    uart_set_rx_thresh(thresh);
    timer_arm_deadline(deadline);

    int rc;
    for (;;) {
        uint32_t st = *UART_STATUS;
        if ((st & UART_ST_RX_ERR) != 0U) {
            rc = 1;
            break;
        }
        if (UART_ST_RX_COUNT(st) >= thresh) {
            rc = 0;
            break;
        }
        if (timer_now64() >= deadline) {
            rc = 2;
            break;
        }
        /* Only sleep if rx_idle_to isn't holding uart_irq continuously high */
        if ((st & UART_ST_RX_IDLE_TO) == 0U) {
            __asm__ volatile ("wfi");
        }
    }

    timer_disarm();
    return rc;
}

static int uart_rx_words(
    volatile uint32_t *dst,
    uint32_t n_words,
    uint32_t rx_timeout_cycles,
    int discard_to_sink
) {
    uint32_t i = 0U;
    while (i < n_words) {
        uint32_t rem   = n_words - i;
        uint32_t chunk = (rem > 8U) ? 8U : rem;
        uint64_t deadline = timer_now64() + (uint64_t)rx_timeout_cycles;
        int rc = uart_wait_bytes(chunk * 4U, deadline);
        if (rc != 0) {
            return rc;
        }
        for (uint32_t j = 0U; j < chunk; j++) {
            uint32_t w = *UART_RX32;
            if (!discard_to_sink) {
                dst[i + j] = w;
            }
        }
        i += chunk;
    }
    return 0;
}

static uint8_t build_flags(uint8_t weights_loaded, uint8_t reused, uint8_t cnn_done) {
    uint8_t f = (uint8_t)(PROTO_VERSION << FLAG_VERSION_SHIFT);
    if (weights_loaded != 0U) {
        f |= FLAG_WEIGHTS_LOADED;
    }
    if (reused != 0U) {
        f |= FLAG_WEIGHTS_REUSED;
    }
    if (cnn_done != 0U) {
        f |= FLAG_CNN_DONE;
    }
    return f;
}

static void send_telemetry(
    uint8_t status,
    uint8_t cmd,
    uint8_t seq,
    uint8_t flags,
    uint8_t pred,
    uint32_t value
) {
    uint8_t pkt[PROTO_RESP_LEN];
    pkt[0] = (uint8_t)PROTO_SOF_DEV;
    pkt[1] = status;
    pkt[2] = cmd;
    pkt[3] = seq;
    pkt[4] = flags;
    pkt[5] = pred;
    pkt[6] = (uint8_t)(value & 0xFFU);
    pkt[7] = (uint8_t)((value >> 8) & 0xFFU);
    pkt[8] = (uint8_t)((value >> 16) & 0xFFU);
    pkt[9] = (uint8_t)((value >> 24) & 0xFFU);

    uint8_t crc = 0U;
    for (uint32_t i = 1U; i <= 9U; i++) {
        crc = crc8_update(crc, pkt[i]);
    }
    pkt[10] = crc;

    for (uint32_t i = 0U; i < PROTO_RESP_LEN; i++) {
        uart_putc(pkt[i]);
    }
}

/* -------------------------------------------------------------------------
 * CNN Accelerator Control Helpers
 * ------------------------------------------------------------------------- */
static void cnn_soft_reset(void) {
    *CNN_CTRL = CNN_CTRL_RESET;
    while ((*CNN_STATUS & (CNN_ST_BUSY | CNN_ST_DONE)) != 0U) {
    }
}

static uint8_t cnn_run_inference(
    uint32_t timeout_cycles,
    uint8_t *pred_out,
    uint32_t *cycles_out
) {
    *CNN_WGHT_ADDR = WEIGHTS_SRAM_ADDR;
    *CNN_IMG_ADDR  = IMG_SRAM_ADDR;
    *CNN_RSLT_ADDR = RSLT_SRAM_ADDR;

    uint64_t deadline = timer_now64() + (uint64_t)timeout_cycles;
    timer_arm_deadline(deadline);

    uint32_t t0 = *TIMER_MTIMELO;
    *CNN_CTRL = CNN_CTRL_START | CNN_CTRL_INT_EN;

    uint8_t timed_out = 0U;
    while ((*CNN_STATUS & CNN_ST_DONE) == 0U) {
        if (timer_now64() >= deadline) {
            timed_out = 1U;
            break;
        }
        __asm__ volatile ("wfi");
    }
    uint32_t t1 = *TIMER_MTIMELO;
    timer_disarm();

    if (timed_out != 0U) {
        cnn_soft_reset();
        *pred_out   = 0xFFU;
        *cycles_out = 0U;
        return STATUS_NACK_CNN_TO;
    }

    /* Acknowledge CNN IRQ line 0 while preserving fc_layer wei_load_done */
    *CNN_CTRL = CNN_CTRL_IRQ_CLR;

    *pred_out   = (uint8_t)(*RSLT_SRAM & 0xFU);
    *cycles_out = t1 - t0;
    return STATUS_ACK_OK;
}

/* -------------------------------------------------------------------------
 * Main Protocol Server Loop
 * ------------------------------------------------------------------------- */
int main(void) {
    /* Disarm timer IRQ BEFORE enabling mie.MTIE (scr1_timer resets mtime=mtimecmp=0) */
    timer_disarm();
    *TIMER_DIVIDER = 0U;
    *TIMER_CONTROL = 1U;

    /* Enable SCR1 IPIC line 0 (CNN wake) & line 1 (UART IRQ) in level-sensitive active-high mode;
     * keep mstatus.MIE=0 and mie = MEIE(11) | MTIE(7) so WFI resumes inline. */
    __asm__ volatile ("csrw 0xBF6, %0" :: "r"(0U));
    __asm__ volatile ("csrw 0xBF7, %0" :: "r"(0x2U));
    __asm__ volatile ("csrw 0xBF6, %0" :: "r"(1U));
    __asm__ volatile ("csrw 0xBF7, %0" :: "r"(0x2U));
    __asm__ volatile ("csrw 0x304, %0" :: "r"(0x880U));

    uint32_t baud_div   = *UART_BAUD & 0xFFFFU;
    uint32_t bit_cycles = (baud_div == 0U) ? 2U : (baud_div + 1U);
    uint32_t quiet_cycles      = 250U  * bit_cycles;
    uint32_t rx_timeout_cycles = 3000U * bit_cycles;
    uint32_t cnn_timeout_cycles = 200000U;

    /* Clear any power-on glitches in UART FIFOs */
    *UART_CTRL = (1U << 8) | UART_CTRL_EN | UART_CTRL_RX_CLR | UART_CTRL_TX_CLR;
    (void)*UART_STATUS;
    (void)*UART_STATUS;

    uint16_t w_cur_words        = 0U;
    uint16_t w_prev_off         = 0U;
    uint16_t w_prev_len         = 0U;
    uint8_t  has_prev_block     = 0U;
    uint8_t  weights_loaded     = 0U;
    uint8_t  cnn_weights_primed = 0U;
    uint32_t frame_cnt          = 0U;

    DIAG_MAILBOX[1] = bit_cycles;
    DIAG_MAILBOX[2] = 0U;
    DIAG_MAILBOX[3] = 0U;
    DIAG_MAILBOX[0] = 0x00000001U; /* Boot complete marker */

    for (;;) {
        /* Wait for SOF = 0xAA while sleeping cleanly in WFI */
        uart_set_rx_thresh(1U);
        uint8_t got_sof = 0U;
        while (got_sof == 0U) {
            uint32_t st = *UART_STATUS;
            if ((st & UART_ST_RX_ERR) != 0U) {
                uart_clear_rx();
            } else if (UART_ST_RX_COUNT(st) != 0U) {
                uint32_t d = *UART_DATA;
                if (((d & 0x100U) != 0U) && ((d & 0xFFU) == PROTO_SOF_HOST)) {
                    got_sof = 1U;
                }
            } else {
                __asm__ volatile ("wfi");
            }
        }

        /* Read 4-byte frame header: CMD, SEQ, LEN_LO, LEN_HI */
        int rc = uart_wait_bytes(4U, timer_now64() + (uint64_t)rx_timeout_cycles);
        if (rc != 0) {
            uart_drain_quiet(quiet_cycles);
            send_telemetry(
                (rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT,
                0U, 0U,
                build_flags(weights_loaded, 0U, 0U),
                0xFFU, w_cur_words
            );
            DIAG_MAILBOX[3] = ++frame_cnt;
            continue;
        }

        uint32_t hdr = *UART_RX32;
        uint8_t  cmd = (uint8_t)(hdr & 0xFFU);
        uint8_t  seq = (uint8_t)((hdr >> 8) & 0xFFU);
        uint16_t len = (uint16_t)((hdr >> 16) & 0xFFFFU);

        uint8_t calc_crc = 0U;
        calc_crc = crc8_update_word_le(calc_crc, hdr);

        if (cmd == CMD_PING) {
            if (len != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_BAD_LEN, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            rc = uart_wait_bytes(1U, timer_now64() + (uint64_t)rx_timeout_cycles);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint8_t rx_crc = (uint8_t)(*UART_DATA & 0xFFU);
            if ((*UART_STATUS & UART_ST_RX_ERR) != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_RX_ERR, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else if (rx_crc != calc_crc) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_CRC, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else {
                send_telemetry(STATUS_ACK_OK, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            }
        } else if (cmd == CMD_WEIGHT_BEGIN) {
            if (len != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_BAD_LEN, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            rc = uart_wait_bytes(1U, timer_now64() + (uint64_t)rx_timeout_cycles);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint8_t rx_crc = (uint8_t)(*UART_DATA & 0xFFU);
            if ((*UART_STATUS & UART_ST_RX_ERR) != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_RX_ERR, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else if (rx_crc != calc_crc) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_CRC, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else {
                cnn_soft_reset();
                w_cur_words        = 0U;
                w_prev_off         = 0U;
                w_prev_len         = 0U;
                has_prev_block     = 0U;
                weights_loaded     = 0U;
                cnn_weights_primed = 0U;
                send_telemetry(STATUS_ACK_OK, cmd, seq, build_flags(0U, 0U, 0U), 0xFFU, 0U);
            }
        } else if (cmd == CMD_WEIGHT_BLOCK) {
            if ((len < 6U) || (((len - 2U) & 3U) != 0U) || (len > (2U + 4U * PROTO_MAX_WBLK_WORDS))) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_BAD_LEN, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint16_t n_words = (uint16_t)((len - 2U) >> 2);

            rc = uart_wait_bytes(2U, timer_now64() + (uint64_t)rx_timeout_cycles);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint8_t  off_lo   = (uint8_t)(*UART_DATA & 0xFFU);
            uint8_t  off_hi   = (uint8_t)(*UART_DATA & 0xFFU);
            uint16_t word_off = (uint16_t)off_lo | ((uint16_t)off_hi << 8);
            calc_crc = crc8_update(calc_crc, off_lo);
            calc_crc = crc8_update(calc_crc, off_hi);

            int in_bounds = (((uint32_t)word_off + (uint32_t)n_words) <= PROTO_WEIGHT_WORDS);
            int is_next   = (word_off == w_cur_words);
            int is_retry  = (has_prev_block != 0U) && (word_off == w_prev_off) && (n_words == w_prev_len);
            int valid_off = in_bounds && (is_next || is_retry);

            /* Receive payload words into WEIGHTS_SRAM (or dummy sink if offset invalid) */
            rc = uart_rx_words(&WEIGHTS_SRAM[in_bounds ? word_off : 0U], n_words, rx_timeout_cycles, !valid_off);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }

            rc = uart_wait_bytes(1U, timer_now64() + (uint64_t)rx_timeout_cycles);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint8_t rx_crc = (uint8_t)(*UART_DATA & 0xFFU);
            if ((*UART_STATUS & UART_ST_RX_ERR) != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_RX_ERR, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }

            if (valid_off) {
                for (uint16_t k = 0U; k < n_words; k++) {
                    calc_crc = crc8_update_word_le(calc_crc, WEIGHTS_SRAM[word_off + k]);
                }
            }

            if (!valid_off) {
                /* Do not trust wire frame without CRC check on discarded bytes, report BAD_OFF */
                send_telemetry(STATUS_NACK_BAD_OFF, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else if (rx_crc != calc_crc) {
                send_telemetry(STATUS_NACK_CRC, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else {
                if (is_next) {
                    w_prev_off     = word_off;
                    w_prev_len     = n_words;
                    has_prev_block = 1U;
                    w_cur_words    = (uint16_t)(word_off + n_words);
                    if (w_cur_words == PROTO_WEIGHT_WORDS) {
                        weights_loaded = 1U;
                    }
                }
                send_telemetry(STATUS_ACK_OK, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            }
        } else if (cmd == CMD_INFER_IMAGE) {
            if (len != PROTO_IMG_BYTES) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_BAD_LEN, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, 0U);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }

            rc = uart_rx_words(IMG_SRAM, PROTO_IMG_WORDS, rx_timeout_cycles, 0);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, 0U);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }

            rc = uart_wait_bytes(1U, timer_now64() + (uint64_t)rx_timeout_cycles);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, 0U);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint8_t rx_crc = (uint8_t)(*UART_DATA & 0xFFU);
            if ((*UART_STATUS & UART_ST_RX_ERR) != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_RX_ERR, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, 0U);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }

            for (uint32_t k = 0U; k < PROTO_IMG_WORDS; k++) {
                calc_crc = crc8_update_word_le(calc_crc, IMG_SRAM[k]);
            }

            if (rx_crc != calc_crc) {
                send_telemetry(STATUS_NACK_CRC, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, 0U);
            } else if (weights_loaded == 0U) {
                send_telemetry(STATUS_NACK_NO_WGHT, cmd, seq, build_flags(0U, 0U, 0U), 0xFFU, w_cur_words);
            } else {
                uint8_t  pred   = 0xFFU;
                uint32_t cycles = 0U;
                uint8_t  inf_st = cnn_run_inference(cnn_timeout_cycles, &pred, &cycles);
                if (inf_st == STATUS_ACK_OK) {
                    uint8_t reused = cnn_weights_primed;
                    cnn_weights_primed = 1U;
                    DIAG_MAILBOX[2] = cycles;
                    send_telemetry(STATUS_ACK_OK, cmd, seq, build_flags(weights_loaded, reused, 1U), pred, cycles);
                } else {
                    cnn_weights_primed = 0U;
                    send_telemetry(inf_st, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, 0U);
                }
            }
        } else if (cmd == CMD_RESET_CNN) {
            if (len != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_BAD_LEN, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            rc = uart_wait_bytes(1U, timer_now64() + (uint64_t)rx_timeout_cycles);
            if (rc != 0) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry((rc == 1) ? STATUS_NACK_RX_ERR : STATUS_NACK_TIMEOUT, cmd, seq,
                               build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
                DIAG_MAILBOX[3] = ++frame_cnt;
                continue;
            }
            uint8_t rx_crc = (uint8_t)(*UART_DATA & 0xFFU);
            if ((*UART_STATUS & UART_ST_RX_ERR) != 0U) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_RX_ERR, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else if (rx_crc != calc_crc) {
                uart_drain_quiet(quiet_cycles);
                send_telemetry(STATUS_NACK_CRC, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            } else {
                cnn_soft_reset();
                cnn_weights_primed = 0U;
                send_telemetry(STATUS_ACK_OK, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
            }
        } else {
            uart_drain_quiet(quiet_cycles);
            send_telemetry(STATUS_NACK_BAD_CMD, cmd, seq, build_flags(weights_loaded, 0U, 0U), 0xFFU, w_cur_words);
        }

        DIAG_MAILBOX[3] = ++frame_cnt;
    }

    return 0;
}
