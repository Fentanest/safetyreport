#ifndef SR_CONTROL_RESOURCE_OBSERVATION_PORT_H
#define SR_CONTROL_RESOURCE_OBSERVATION_PORT_H
#include <stdint.h>
/* Normative ABI implemented ONLY by the (na) app_file_storage owner.
 * Input: UTF-8 native resourceScope identity JSON. Output: schema.json
 * resourceSnapshotReply without a campaign-minted ro2 receipt. Native owner refs
 * come from the storage plugin/worker registrar, never closeRoot caller strings.
 * Return 0: JSON returned (including unknown observations), 1: bad binding,
 * 2: unavailable bridge, 3: native read failure. No caller counts accepted. */
int32_t sr_control_resource_observe(const uint8_t *scope_json, uint64_t scope_len,
    uint8_t **output_json, uint64_t *output_len);
int32_t sr_control_resource_seal(const uint8_t *scope_json, uint64_t scope_len,
    uint8_t **output_json, uint64_t *output_len);
void sr_control_resource_free(uint8_t *output_json, uint64_t output_len);
#endif
