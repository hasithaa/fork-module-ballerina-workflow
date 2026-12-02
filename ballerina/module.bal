// Copyright (c) 2026, WSO2 LLC. (https://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied. See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/jballerina.java;
import ballerina/lang.runtime;

# Flag indicating whether the singleton program has been started.
isolated boolean programStarted = false;

# Module initialization function.
# Initializes the workflow runtime configuration and registers a graceful-stop
# handler. Polling is NOT started here — the compiler plugin generates a
# wfInternal:startWorkflowRuntime() call as the last module-level statement
# in the user's module, guaranteeing that all workflow registrations complete
# before the Temporal worker begins polling.
#
# + return - An error if initialization fails, otherwise nil
function init() returns error? {
    initModule();
    registerDurableAgentRunnerNatives();
    check initWorkflowRuntime();
    runtime:onGracefulStop(stopWorkflowRuntime);
}

# Initializes the workflow module.
# This captures the module reference for creating Ballerina record values in native code.
function initModule() = @java:Method {
    'class: "io.ballerina.lib.workflow.ModuleUtils",
    name: "setModule"
} external;

# Initializes the workflow program with the configured settings.
# This creates the workflow client and program that will be shared across
# all workflow executions in this runtime.
#
# Performs mode-based validation:
# - IN_MEMORY: Deprecated alias of an in-memory EMBEDDED run; all other config fields are ignored.
# - EMBEDDED: The engine of ballerina/workflow.runtime in this process, on the configured database.
# - LOCAL: Connects to a local dev server; auth fields are ignored.
# - CLOUD: Requires url, namespace, and authentication (apiKey or mTLS).
# - SELF_HOSTED: Requires url; authentication is optional.
#
# + return - An error if initialization or validation fails, otherwise nil
isolated function initWorkflowRuntime() returns error? {
    lock {
        if programStarted {
            return;
        }
        Mode currentMode = mode;
        if currentMode == IN_MEMORY {
            check initInMemoryProgramNative();
            programStarted = true;
            return;
        }
        if currentMode == EMBEDDED {
            // No server URL or credentials: the engine runs in this process on the configured database.
            [int, int, ActivityRetryPolicy] [embeddedWorkflows, embeddedActivities, embeddedRetryPolicy] =
                    check schedulerSettings();
            EmbeddedConfig db = embedded;
            if db.database != "sqlite" && db.database != "postgres" && db.database != "mysql"
                    && db.database != "oracle" && db.database != "mssql" {
                return error("'embedded.database' must be \"sqlite\", \"postgres\", \"mysql\", \"oracle\" or "
                        + "\"mssql\", got \"" + db.database + "\"");
            }
            if db.database != "sqlite" && db.url == "" {
                return error("'embedded.url' is required when 'embedded.database' is \"" + db.database + "\"");
            }
            if db.poolSize <= 0 {
                return error("'embedded.poolSize' must be a positive integer, got " + db.poolSize.toString());
            }
            if db.retentionDays < 0 {
                return error("'embedded.retentionDays' must be zero or positive, got " + db.retentionDays.toString());
            }
            check initEmbeddedProgramNative(namespace, taskQueue, embeddedWorkflows, embeddedActivities,
                    embeddedRetryPolicy, db.cloneReadOnly(), deploymentName, buildId);
            programStarted = true;
            return;
        }

        // Validate url for CLOUD and SELF_HOSTED (must be explicitly provided)
        string currentUrl = url;
        if currentUrl == "" {
            return error("'url' is required for " + currentMode + " mode");
        }

        // Validate authentication for CLOUD (must have apiKey or mTLS)
        // Treat empty string as absent so "authApiKey = \"\"" is equivalent to not set.
        string? currentApiKey = authApiKey == "" ? () : authApiKey;
        string? currentMtlsCert = authMtlsCert == "" ? () : authMtlsCert;
        string? currentMtlsKey = authMtlsKey == "" ? () : authMtlsKey;
        if currentMode == CLOUD {
            if currentApiKey is () && (currentMtlsCert is () || currentMtlsKey is ()) {
                return error("CLOUD mode requires authentication: "
                        + "provide either 'authApiKey' or both 'authMtlsCert' and 'authMtlsKey'");
            }
        }

        // Validate mTLS pair completeness (both or neither) when at least one is provided
        if currentMtlsCert is () != currentMtlsKey is () {
            return error("Both 'authMtlsCert' and 'authMtlsKey' must be provided together");
        }

        [int, int, ActivityRetryPolicy] [concurrentWorkflows, concurrentActivities, defaultRetryPolicy] =
                check schedulerSettings();

        // For LOCAL mode, ignore auth fields; coalesce nil → "" for native layer
        string effectiveApiKey = currentMode == LOCAL ? "" : (currentApiKey ?: "");
        string effectiveMtlsCert = currentMode == LOCAL ? "" : (currentMtlsCert ?: "");
        string effectiveMtlsKey = currentMode == LOCAL ? "" : (currentMtlsKey ?: "");
        string effectiveCaCert = currentMode == LOCAL ? "" : (authCaCert ?: "");

        check initProgramNative(currentUrl, namespace, taskQueue,
                concurrentWorkflows, concurrentActivities,
                effectiveApiKey, effectiveMtlsCert, effectiveMtlsKey, effectiveCaCert,
                defaultRetryPolicy);
        programStarted = true;
    }
}

# Validates the scheduler and default retry settings shared by the server and embedded modes.
#
# + return - The workflow and activity concurrency and the default activity retry policy, or an error
isolated function schedulerSettings() returns [int, int, ActivityRetryPolicy]|error {
    // Validate scheduler fields
    int concurrentWorkflows = maxConcurrentWorkflows;
    int concurrentActivities = maxConcurrentActivities;
    if concurrentWorkflows <= 0 {
        return error("'maxConcurrentWorkflows' must be a positive integer, got "
            + concurrentWorkflows.toString());
    }
    if concurrentWorkflows > 2147483647 {
        return error("'maxConcurrentWorkflows' must not exceed 2147483647 (Integer.MAX_VALUE), got "
            + concurrentWorkflows.toString());
    }
    if concurrentActivities <= 0 {
        return error("'maxConcurrentActivities' must be a positive integer, got "
            + concurrentActivities.toString());
    }
    if concurrentActivities > 2147483647 {
        return error("'maxConcurrentActivities' must not exceed 2147483647 (Integer.MAX_VALUE), got "
            + concurrentActivities.toString());
    }

    // Validate default retry policy fields
    int retryInitialInterval = activityRetryInitialInterval;
    decimal retryBackoff = activityRetryBackoffCoefficient;
    int retryMaxInterval = activityRetryMaximumInterval;
    int retryMaxAttempts = activityRetryMaximumAttempts;
    if retryInitialInterval <= 0 {
        return error("'activityRetryInitialInterval' must be a positive integer, got "
            + retryInitialInterval.toString());
    }
    if retryBackoff < 1.0d {
        return error("'activityRetryBackoffCoefficient' must be >= 1.0, got "
            + retryBackoff.toString());
    }
    if retryMaxInterval < 0 {
        return error("'activityRetryMaximumInterval' must be a non-negative integer, got "
            + retryMaxInterval.toString());
    }
    if retryMaxAttempts < 0 {
        return error("'activityRetryMaximumAttempts' must be a non-negative integer, got "
            + retryMaxAttempts.toString());
    }

    // Build the ActivityRetryPolicy record for the native layer.
    // maximumIntervalInSeconds is only set when retryMaxInterval > 0 (0 means no cap).
    ActivityRetryPolicy defaultRetryPolicy = {
        initialIntervalInSeconds: retryInitialInterval,
        backoffCoefficient: retryBackoff,
        maximumAttempts: retryMaxAttempts
    };
    if retryMaxInterval > 0 {
        defaultRetryPolicy.maximumIntervalInSeconds = retryMaxInterval;
    }
    return [concurrentWorkflows, concurrentActivities, defaultRetryPolicy];
}

# Initializes the workflow program on the embedded engine of `ballerina/workflow.runtime`.
#
# + namespace - The workflow namespace
# + taskQueue - The task queue name
# + maxConcurrentWorkflows - Maximum concurrent workflow executions
# + maxConcurrentActivities - Maximum concurrent activity executions
# + defaultRetryPolicy - Default activity retry policy
# + database - The embedded engine's database
# + deploymentName - Worker deployment for versioning (empty for the task queue)
# + buildId - Version of the workflow code (empty to run unversioned)
# + return - An error if initialization fails, otherwise nil
isolated function initEmbeddedProgramNative(
        string namespace,
        string taskQueue,
        int maxConcurrentWorkflows,
        int maxConcurrentActivities,
        ActivityRetryPolicy defaultRetryPolicy,
        readonly & EmbeddedConfig database,
        string deploymentName,
        string buildId
) returns error? = @java:Method {
    'class: "io.ballerina.lib.workflow.worker.WorkflowWorkerNative",
    name: "initEmbeddedWorker"
} external;

# Native function to initialize the singleton program.
#
# + url - The workflow server URL
# + namespace - The workflow namespace
# + taskQueue - The task queue name
# + maxConcurrentWorkflows - Maximum concurrent workflow executions
# + maxConcurrentActivities - Maximum concurrent activity executions
# + apiKey - API key for authentication (empty string if not used)
# + mtlsCert - Path to mTLS certificate file (empty string if not used)
# + mtlsKey - Path to mTLS private key file (empty string if not used)
# + caCert - Path to CA certificate for server trust (empty string to use JVM default trust store)
# + defaultRetryPolicy - Default activity retry policy
# + return - An error if initialization fails, otherwise nil
isolated function initProgramNative(
        string url,
        string namespace,
        string taskQueue,
        int maxConcurrentWorkflows,
        int maxConcurrentActivities,
        string apiKey,
        string mtlsCert,
        string mtlsKey,
        string caCert,
        ActivityRetryPolicy defaultRetryPolicy
) returns error? = @java:Method {
    'class: "io.ballerina.lib.workflow.worker.WorkflowWorkerNative",
    name: "initSingletonWorker"
} external;

# Initializes an in-memory workflow program using an embedded test server.
# No external server connection is required. Workflows are not persisted
# and are lost on restart. Signal-based communication is supported when
# the workflow ID is known.
#
# + return - An error if initialization fails, otherwise nil
isolated function initInMemoryProgramNative() returns error? = @java:Method {
    'class: "io.ballerina.lib.workflow.worker.WorkflowWorkerNative",
    name: "initInMemoryWorker"
} external;
