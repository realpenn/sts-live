#include "STSOnnxRuntimeBridge.h"

#include <onnxruntime_c_api.h>
#include <stdlib.h>
#include <string.h>

struct STSVADSession {
    const OrtApi *api;
    OrtEnv *environment;
    OrtSessionOptions *options;
    OrtSession *session;
};

static void copy_error(char *destination, size_t capacity, const char *message) {
    if (destination == NULL || capacity == 0) {
        return;
    }
    const char *source = message == NULL ? "unknown ONNX Runtime error" : message;
    size_t length = strlen(source);
    if (length >= capacity) {
        length = capacity - 1;
    }
    memcpy(destination, source, length);
    destination[length] = '\0';
}

static int consume_status(
    const OrtApi *api,
    OrtStatus *status,
    char *error_message,
    size_t error_message_capacity
) {
    if (status == NULL) {
        return 1;
    }
    copy_error(error_message, error_message_capacity, api->GetErrorMessage(status));
    api->ReleaseStatus(status);
    return 0;
}

void sts_vad_destroy_session(STSVADSession *session) {
    if (session == NULL) {
        return;
    }
    if (session->session != NULL) {
        session->api->ReleaseSession(session->session);
    }
    if (session->options != NULL) {
        session->api->ReleaseSessionOptions(session->options);
    }
    if (session->environment != NULL) {
        session->api->ReleaseEnv(session->environment);
    }
    free(session);
}

STSVADSession *sts_vad_create_session(
    const char *model_path,
    char *error_message,
    size_t error_message_capacity
) {
    if (model_path == NULL || model_path[0] == '\0') {
        copy_error(error_message, error_message_capacity, "model path is empty");
        return NULL;
    }

    const OrtApi *api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (api == NULL) {
        copy_error(error_message, error_message_capacity, "requested ONNX Runtime C API is unavailable");
        return NULL;
    }

    STSVADSession *bridge = calloc(1, sizeof(STSVADSession));
    if (bridge == NULL) {
        copy_error(error_message, error_message_capacity, "could not allocate VAD session");
        return NULL;
    }
    bridge->api = api;

    if (!consume_status(
        api,
        api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "sts-silero-vad", &bridge->environment),
        error_message,
        error_message_capacity
    )) {
        sts_vad_destroy_session(bridge);
        return NULL;
    }
    if (!consume_status(
        api,
        api->CreateSessionOptions(&bridge->options),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->SetIntraOpNumThreads(bridge->options, 1),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->SetInterOpNumThreads(bridge->options, 1),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->SetSessionGraphOptimizationLevel(bridge->options, ORT_ENABLE_ALL),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->CreateSession(bridge->environment, model_path, bridge->options, &bridge->session),
        error_message,
        error_message_capacity
    )) {
        sts_vad_destroy_session(bridge);
        return NULL;
    }

    return bridge;
}

int sts_vad_run_vad(
    STSVADSession *session,
    const float *samples,
    size_t sample_count,
    const float *state,
    size_t state_count,
    int64_t sample_rate,
    float *probability,
    float *next_state,
    size_t next_state_count,
    char *error_message,
    size_t error_message_capacity
) {
    if (session == NULL || samples == NULL || state == NULL
        || probability == NULL || next_state == NULL) {
        copy_error(error_message, error_message_capacity, "VAD inference received a null argument");
        return 0;
    }
    if (sample_count != 576 || state_count != 256 || next_state_count != 256) {
        copy_error(error_message, error_message_capacity, "VAD tensor shape does not match Silero v6");
        return 0;
    }
    if (sample_rate != 16000) {
        copy_error(error_message, error_message_capacity, "Silero v6 requires a 16000 Hz sample rate");
        return 0;
    }

    const OrtApi *api = session->api;
    OrtMemoryInfo *memory_info = NULL;
    OrtValue *inputs[3] = { NULL, NULL, NULL };
    OrtValue *outputs[2] = { NULL, NULL };
    OrtTensorTypeAndShapeInfo *output_info[2] = { NULL, NULL };
    const int64_t input_shape[2] = { 1, (int64_t) sample_count };
    const int64_t state_shape[3] = { 2, 1, 128 };
    const int64_t sample_rate_shape[1] = { 1 };
    const char *input_names[3] = { "input", "state", "sr" };
    const char *output_names[2] = { "output", "stateN" };
    int succeeded = 0;

    if (!consume_status(
        api,
        api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory_info),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->CreateTensorWithDataAsOrtValue(
            memory_info,
            (void *) samples,
            sample_count * sizeof(float),
            input_shape,
            2,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &inputs[0]
        ),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->CreateTensorWithDataAsOrtValue(
            memory_info,
            (void *) state,
            state_count * sizeof(float),
            state_shape,
            3,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &inputs[1]
        ),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->CreateTensorWithDataAsOrtValue(
            memory_info,
            &sample_rate,
            sizeof(sample_rate),
            sample_rate_shape,
            1,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64,
            &inputs[2]
        ),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->Run(
            session->session,
            NULL,
            input_names,
            (const OrtValue *const *) inputs,
            3,
            output_names,
            2,
            outputs
        ),
        error_message,
        error_message_capacity
    )) {
        goto cleanup;
    }

    size_t probability_count = 0;
    size_t output_state_count = 0;
    enum ONNXTensorElementDataType probability_type;
    enum ONNXTensorElementDataType state_type;
    if (!consume_status(
        api,
        api->GetTensorTypeAndShape(outputs[0], &output_info[0]),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->GetTensorTypeAndShape(outputs[1], &output_info[1]),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->GetTensorElementType(output_info[0], &probability_type),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->GetTensorElementType(output_info[1], &state_type),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->GetTensorShapeElementCount(output_info[0], &probability_count),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->GetTensorShapeElementCount(output_info[1], &output_state_count),
        error_message,
        error_message_capacity
    )) {
        goto cleanup;
    }
    if (probability_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT
        || state_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT
        || probability_count != 1
        || output_state_count != 256) {
        copy_error(error_message, error_message_capacity, "Silero v6 returned unexpected output tensors");
        goto cleanup;
    }

    float *probability_data = NULL;
    float *state_data = NULL;
    if (!consume_status(
        api,
        api->GetTensorMutableData(outputs[0], (void **) &probability_data),
        error_message,
        error_message_capacity
    ) || !consume_status(
        api,
        api->GetTensorMutableData(outputs[1], (void **) &state_data),
        error_message,
        error_message_capacity
    )) {
        goto cleanup;
    }
    *probability = probability_data[0];
    memcpy(next_state, state_data, 256 * sizeof(float));
    succeeded = 1;

cleanup:
    for (size_t index = 0; index < 2; index += 1) {
        if (output_info[index] != NULL) {
            api->ReleaseTensorTypeAndShapeInfo(output_info[index]);
        }
    }
    for (size_t index = 0; index < 2; index += 1) {
        if (outputs[index] != NULL) {
            api->ReleaseValue(outputs[index]);
        }
    }
    for (size_t index = 0; index < 3; index += 1) {
        if (inputs[index] != NULL) {
            api->ReleaseValue(inputs[index]);
        }
    }
    if (memory_info != NULL) {
        api->ReleaseMemoryInfo(memory_info);
    }
    return succeeded;
}
