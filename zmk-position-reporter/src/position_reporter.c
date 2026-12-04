/*
 * Position reporter: tells a companion app on the host which physical keys are
 * held and which layers are active, over the vendor raw HID interface provided
 * by zzeneg/zmk-raw-hid (USB and BLE). The normal keyboard reports are not
 * touched, so the keyboard types the same on any computer.
 *
 * Runs on the central (left) half only: the central raises
 * zmk_position_state_changed / zmk_sensor_event for the peripheral's keys and
 * encoder too, so it sees every physical key.
 *
 * Reports are CONFIG_RAW_HID_REPORT_SIZE bytes, zero padded. Protocol v1:
 *
 *   device -> host
 *     0x01 KEY     [1] position  [2] pressed (0/1)  [3] source (0 = central/left,
 *                  1 + n = peripheral n, i.e. 1 = right)  [4..7] layer bitmap (LE)
 *                  [8] on press: the layer whose binding ZMK uses for this key (highest
 *                  active layer that is not &trans there); 0xFF on release / unknown
 *     0x02 LAYERS  [1] highest active layer  [2..5] layer bitmap (LE)
 *     0x03 HELLO   [1] protocol version  [2] key count  [3] layer count
 *                  [4] sensor count  [5..8] layer bitmap (LE)  [9] highest layer
 *                  [10..] bitmap of held positions (bit n = position n)
 *     0x04 SENSOR  [1] sensor index  [2] direction (int8, +1 / -1)
 *                  [3] virtual position (key count + sensor index)  [4..7] layers
 *
 *   host -> device
 *     0x03 HELLO   request: the device answers with a HELLO.
 *
 * Layer bitmaps are by layer index (keymap order), bit set = layer active; the
 * default layer is always reported active.
 *
 * Sending happens on a low-priority thread: the USB path waits up to 30 ms for
 * the host to poll and the BLE path may wait for buffers, and neither may delay
 * key processing. If the queue overflows, a HELLO (full state) follows once it
 * has drained.
 *
 * SPDX-License-Identifier: MIT
 */

#include <string.h>

#include <zephyr/device.h>
#include <zephyr/devicetree.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/atomic.h>
#include <zephyr/sys/byteorder.h>
#include <zephyr/sys/util.h>

#include <raw_hid/events.h>

#include <zmk/behavior.h>
#include <zmk/event_manager.h>
#include <zmk/events/endpoint_changed.h>
#include <zmk/events/layer_state_changed.h>
#include <zmk/events/position_state_changed.h>
#include <zmk/events/sensor_event.h>
#include <zmk/keymap.h>
#include <zmk/matrix.h>
#include <zmk/sensors.h>

LOG_MODULE_DECLARE(zmk, CONFIG_ZMK_LOG_LEVEL);

#define PROTOCOL_VERSION 1

#define MSG_KEY 0x01
#define MSG_LAYERS 0x02
#define MSG_HELLO 0x03
#define MSG_SENSOR 0x04

#define REPORT_SIZE CONFIG_RAW_HID_REPORT_SIZE
#define HELLO_BITMAP_OFFSET 10
#define HELD_BITS ((REPORT_SIZE - HELLO_BITMAP_OFFSET) * 8)

BUILD_ASSERT(REPORT_SIZE >= 16 && REPORT_SIZE <= 255, "RAW_HID_REPORT_SIZE out of range");
BUILD_ASSERT(ZMK_KEYMAP_LEN <= HELD_BITS, "HELLO cannot hold every key position");
BUILD_ASSERT(ZMK_KEYMAP_LEN + ZMK_KEYMAP_SENSORS_LEN <= 255, "positions must fit a byte");

struct reporter_msg {
    uint8_t type;
    uint8_t a;
    uint8_t b;
    uint8_t c;
    uint8_t d;
    uint32_t layers;
};

K_MSGQ_DEFINE(reporter_q, sizeof(struct reporter_msg), CONFIG_ZMK_POSITION_REPORTER_QUEUE_SIZE,
              4);

static ATOMIC_DEFINE(held, HELD_BITS);
static atomic_t resync;

static uint32_t layer_bitmap(void) {
    uint32_t out = 0;
    for (int idx = 0; idx < MIN(ZMK_KEYMAP_LAYERS_LEN, 32); idx++) {
        zmk_keymap_layer_id_t id = zmk_keymap_layer_index_to_id(idx);
        if (id != ZMK_KEYMAP_LAYER_ID_INVAL && zmk_keymap_layer_active(id)) {
            out |= BIT(idx);
        }
    }
    return out;
}

/*
 * The layer (index) whose binding a key press uses: like ZMK's keymap, the highest active layer
 * where the position is not &trans. Lets the host map a key bound to &none on one layer that
 * shows through transparent keys on the layers above.
 */
static uint8_t resolved_layer(uint32_t position) {
    for (int idx = MIN(ZMK_KEYMAP_LAYERS_LEN, 32) - 1; idx >= 0; idx--) {
        zmk_keymap_layer_id_t id = zmk_keymap_layer_index_to_id(idx);
        if (id == ZMK_KEYMAP_LAYER_ID_INVAL || !zmk_keymap_layer_active(id)) {
            continue;
        }
#if DT_HAS_COMPAT_STATUS_OKAY(zmk_behavior_transparent)
        const struct zmk_behavior_binding *binding =
            zmk_keymap_get_layer_binding_at_idx(id, position);
        if (binding == NULL || binding->behavior_dev == NULL ||
            strcmp(binding->behavior_dev,
                   DEVICE_DT_NAME(DT_INST(0, zmk_behavior_transparent))) == 0) {
            continue;
        }
#endif
        return idx;
    }
    return 0xFF;
}

static void enqueue(struct reporter_msg msg) {
    if (k_msgq_put(&reporter_q, &msg, K_NO_WAIT) != 0) {
        atomic_set(&resync, 1);
    }
}

static void send_report(const uint8_t *report) {
    raise_raw_hid_sent_event(
        (struct raw_hid_sent_event){.data = (uint8_t *)report, .length = REPORT_SIZE});
}

static void send_msg(const struct reporter_msg *msg) {
    uint8_t report[REPORT_SIZE] = {0};
    report[0] = msg->type;

    switch (msg->type) {
    case MSG_KEY:
    case MSG_SENSOR:
        report[1] = msg->a;
        report[2] = msg->b;
        report[3] = msg->c;
        sys_put_le32(msg->layers, &report[4]);
        report[8] = msg->d;
        break;
    case MSG_LAYERS:
        report[1] = msg->a;
        sys_put_le32(msg->layers, &report[2]);
        break;
    case MSG_HELLO:
        report[1] = PROTOCOL_VERSION;
        report[2] = ZMK_KEYMAP_LEN;
        report[3] = ZMK_KEYMAP_LAYERS_LEN;
        report[4] = ZMK_KEYMAP_SENSORS_LEN;
        sys_put_le32(layer_bitmap(), &report[5]);
        report[9] = zmk_keymap_highest_layer_active();
        for (int pos = 0; pos < ZMK_KEYMAP_LEN; pos++) {
            if (atomic_test_bit(held, pos)) {
                report[HELLO_BITMAP_OFFSET + pos / 8] |= BIT(pos % 8);
            }
        }
        break;
    default:
        return;
    }

    send_report(report);
}

static void reporter_thread(void *p1, void *p2, void *p3) {
    struct reporter_msg msg;
    const struct reporter_msg hello = {.type = MSG_HELLO};

    while (true) {
        if (k_msgq_get(&reporter_q, &msg, K_FOREVER) == 0) {
            send_msg(&msg);
        }
        if (k_msgq_num_used_get(&reporter_q) == 0 && atomic_cas(&resync, 1, 0)) {
            send_msg(&hello);
        }
    }
}

K_THREAD_DEFINE(position_reporter, CONFIG_ZMK_POSITION_REPORTER_STACK_SIZE, reporter_thread, NULL,
                NULL, NULL, CONFIG_ZMK_POSITION_REPORTER_THREAD_PRIORITY, 0, 0);

/* Give the host a moment to subscribe after switching USB/BLE or profiles. */
static void hello_work_cb(struct k_work *work) { enqueue((struct reporter_msg){.type = MSG_HELLO}); }

static K_WORK_DELAYABLE_DEFINE(hello_work, hello_work_cb);

static int position_listener(const zmk_event_t *eh) {
    const struct zmk_position_state_changed *ev = as_zmk_position_state_changed(eh);
    if (ev == NULL || ev->position >= ZMK_KEYMAP_LEN) {
        return ZMK_EV_EVENT_BUBBLE;
    }

    atomic_set_bit_to(held, ev->position, ev->state);
    enqueue((struct reporter_msg){
        .type = MSG_KEY,
        .a = ev->position,
        .b = ev->state ? 1 : 0,
        .c = ev->source == ZMK_POSITION_STATE_CHANGE_SOURCE_LOCAL ? 0 : ev->source + 1,
        .d = ev->state ? resolved_layer(ev->position) : 0xFF,
        .layers = layer_bitmap(),
    });
    return ZMK_EV_EVENT_BUBBLE;
}

ZMK_LISTENER(position_reporter_pos, position_listener);
ZMK_SUBSCRIPTION(position_reporter_pos, zmk_position_state_changed);

static int layer_listener(const zmk_event_t *eh) {
    if (as_zmk_layer_state_changed(eh) != NULL) {
        enqueue((struct reporter_msg){
            .type = MSG_LAYERS,
            .a = zmk_keymap_highest_layer_active(),
            .layers = layer_bitmap(),
        });
    }
    return ZMK_EV_EVENT_BUBBLE;
}

ZMK_LISTENER(position_reporter_layer, layer_listener);
ZMK_SUBSCRIPTION(position_reporter_layer, zmk_layer_state_changed);

#if ZMK_KEYMAP_SENSORS_LEN > 0
static int sensor_listener(const zmk_event_t *eh) {
    const struct zmk_sensor_event *ev = as_zmk_sensor_event(eh);
    if (ev == NULL || ev->channel_data_size < 1) {
        return ZMK_EV_EVENT_BUBBLE;
    }

    // Copy out of the packed event struct (no unaligned pointer).
    const struct sensor_value value = ev->channel_data[0].value;
    int direction = value.val1 != 0 ? value.val1 : value.val2;
    if (direction != 0) {
        enqueue((struct reporter_msg){
            .type = MSG_SENSOR,
            .a = ev->sensor_index,
            .b = (uint8_t)(int8_t)(direction > 0 ? 1 : -1),
            .c = ZMK_KEYMAP_LEN + ev->sensor_index,
            .d = 0xFF,
            .layers = layer_bitmap(),
        });
    }
    return ZMK_EV_EVENT_BUBBLE;
}

ZMK_LISTENER(position_reporter_sensor, sensor_listener);
ZMK_SUBSCRIPTION(position_reporter_sensor, zmk_sensor_event);
#endif

static int endpoint_listener(const zmk_event_t *eh) {
    if (as_zmk_endpoint_changed(eh) != NULL) {
        k_work_reschedule(&hello_work, K_SECONDS(1));
    }
    return ZMK_EV_EVENT_BUBBLE;
}

ZMK_LISTENER(position_reporter_endpoint, endpoint_listener);
ZMK_SUBSCRIPTION(position_reporter_endpoint, zmk_endpoint_changed);

static int received_listener(const zmk_event_t *eh) {
    const struct raw_hid_received_event *ev = as_raw_hid_received_event(eh);
    if (ev != NULL && ev->length >= 1 && ev->data[0] == MSG_HELLO) {
        enqueue((struct reporter_msg){.type = MSG_HELLO});
    }
    return ZMK_EV_EVENT_BUBBLE;
}

ZMK_LISTENER(position_reporter_received, received_listener);
ZMK_SUBSCRIPTION(position_reporter_received, raw_hid_received_event);
