#ifndef UART_PROTO_H
#define UART_PROTO_H

#include <stdint.h>

/* -------------------------------------------------------------------------
 * Hardware MMIO Map
 * ------------------------------------------------------------------------- */
#define CNN_CTRL            ((volatile uint32_t *)0x40000000U)
#define CNN_STATUS          ((volatile uint32_t *)0x40000004U)
#define CNN_IMG_ADDR        ((volatile uint32_t *)0x40000008U)
#define CNN_WGHT_ADDR       ((volatile uint32_t *)0x4000000CU)
#define CNN_RSLT_ADDR       ((volatile uint32_t *)0x40000010U)

#define UART_DATA           ((volatile uint32_t *)0x40001000U)
#define UART_STATUS         ((volatile uint32_t *)0x40001004U)
#define UART_CTRL           ((volatile uint32_t *)0x40001008U)
#define UART_BAUD           ((volatile uint32_t *)0x4000100CU)
#define UART_RX32           ((volatile uint32_t *)0x40001010U)

#define TIMER_CONTROL       ((volatile uint32_t *)0x00490000U)
#define TIMER_DIVIDER       ((volatile uint32_t *)0x00490004U)
#define TIMER_MTIMELO       ((volatile uint32_t *)0x00490008U)
#define TIMER_MTIMEHI       ((volatile uint32_t *)0x0049000CU)
#define TIMER_MTIMECMPLO    ((volatile uint32_t *)0x00490010U)
#define TIMER_MTIMECMPHI    ((volatile uint32_t *)0x00490014U)

/* -------------------------------------------------------------------------
 * 64 KB SRAM Layout
 * ------------------------------------------------------------------------- */
#define WEIGHTS_SRAM_ADDR   0x00003000U /* 3380 words (0x3000..0x64CF) */
#define IMG_SRAM_ADDR       0x00006800U /*  196 words (0x6800..0x6B0F) */
#define RSLT_SRAM_ADDR      0x00006C00U /*    1 word  (0x6C00..0x6C03) */
#define DIAG_MAILBOX_ADDR   0x0000F000U /* Diagnostic/trap mailbox      */

#define WEIGHTS_SRAM        ((volatile uint32_t *)WEIGHTS_SRAM_ADDR)
#define IMG_SRAM            ((volatile uint32_t *)IMG_SRAM_ADDR)
#define RSLT_SRAM           ((volatile uint32_t *)RSLT_SRAM_ADDR)
#define DIAG_MAILBOX        ((volatile uint32_t *)DIAG_MAILBOX_ADDR)

/* -------------------------------------------------------------------------
 * Peripheral Bit Masks
 * ------------------------------------------------------------------------- */
#define UART_ST_TX_FULL     (1U << 0)
#define UART_ST_TX_EMPTY    (1U << 1)
#define UART_ST_TX_BUSY     (1U << 4)
#define UART_ST_RX_OVERRUN  (1U << 5)
#define UART_ST_FRAME_ERR   (1U << 6)
#define UART_ST_RX_ERR      (UART_ST_RX_OVERRUN | UART_ST_FRAME_ERR)
#define UART_ST_RX_BUSY     (1U << 24)
#define UART_ST_RX_IDLE_TO  (1U << 25)
#define UART_ST_RX_COUNT(s) (((s) >> 8) & 0xFFU)

#define UART_CTRL_EN        0x07U       /* tx_en | rx_en | rx_irq_en */
#define UART_CTRL_RX_CLR    (1U << 5)
#define UART_CTRL_TX_CLR    (1U << 6)

#define CNN_CTRL_START      (1U << 0)
#define CNN_CTRL_INT_EN     (1U << 1)
#define CNN_CTRL_RESET      (1U << 2)
#define CNN_CTRL_IRQ_CLR    (1U << 3)

#define CNN_ST_BUSY         (1U << 0)
#define CNN_ST_DONE         (1U << 1)

/* -------------------------------------------------------------------------
 * Serial Framing & Telemetry Protocol Constants
 * ------------------------------------------------------------------------- */
#define PROTO_VERSION           1U
#define PROTO_SOF_HOST          0xAAU
#define PROTO_SOF_DEV           0x55U

#define PROTO_WEIGHT_WORDS      3380U
#define PROTO_IMG_WORDS         196U
#define PROTO_IMG_BYTES         784U
#define PROTO_MAX_WBLK_WORDS    256U
#define PROTO_RESP_LEN          11U

#define CMD_PING                0x01U
#define CMD_WEIGHT_BEGIN        0x02U
#define CMD_WEIGHT_BLOCK        0x03U
#define CMD_INFER_IMAGE         0x04U
#define CMD_RESET_CNN           0x05U

#define STATUS_ACK_OK           0x00U
#define STATUS_NACK_CRC         0x01U
#define STATUS_NACK_RX_ERR      0x02U
#define STATUS_NACK_TIMEOUT     0x03U
#define STATUS_NACK_BAD_CMD     0x04U
#define STATUS_NACK_BAD_LEN     0x05U
#define STATUS_NACK_NO_WGHT     0x06U
#define STATUS_NACK_BAD_OFF     0x07U
#define STATUS_NACK_CNN_TO      0x08U

#define FLAG_WEIGHTS_LOADED     (1U << 0)
#define FLAG_WEIGHTS_REUSED     (1U << 1)
#define FLAG_CNN_DONE           (1U << 2)
#define FLAG_VERSION_SHIFT      4U

#endif /* UART_PROTO_H */
