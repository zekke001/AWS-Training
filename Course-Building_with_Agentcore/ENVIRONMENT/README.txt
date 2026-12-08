Lab 1 | From a Strands agent to an Amazon Bedrock AgentCore Harness
=================================================================

This repository reproduces the customer support agent from Lab 1 of the course
"01-Building Agentic AI with Amazon Bedrock AgentCore" in a customer-owned AWS
account. An administrator provisions the lab resources and grants the required
permissions. Students run the notebooks in Amazon SageMaker Studio using its
execution role.

The demo answers one question in two execution environments: when did a
customer's product warranty expire? Initially, Strands runs the agent loop in
the notebook. After migration, a managed AgentCore Harness runs the agent and
the notebook acts as a client. Both use the same warranty records and tools.

Files and recommended order
---------------------------

1-Strands_AgentCore_Implementation_Guide.pdf
  Start here. The guide walks through the deployment in order, pairing notebook
  activities with the administrator steps that make them work in a new account.
  It covers IAM roles and policies, Cognito, Systems Manager Parameter Store,
  the warranty table and Lambda function, AgentCore Memory, Gateway and Harness.
  Use the guide alongside notebook 1 for the initial build.

1-Strands_AgentCore_Clean.ipynb
  Recreates the course lab agent with the Strands Agents SDK. It tests local
  support tools, seeds customer interactions in AgentCore Memory and connects
  Strands to the Gateway using a Cognito access token. The final activities
  create a Harness, attach the existing memory and Gateway, and invoke the
  managed agent to verify a warranty lookup.

2-RemoveHarnessBackToStrands.ipynb
  Run after notebook 1 to return the demo to notebook-based execution. It
  reconstructs the Strands agent, obtains a token from the existing Cognito
  app client and tests the warranty tool before removing the selected Harness.
  The rollback preserves shared memory, Gateway, Lambda, DynamoDB and Cognito.
  Its final check verifies that Strands can still query the warranty table
  through the Gateway after the Harness has been removed.

3-MigrateAgentToAgentcore.ipynb
  Run after the rollback to recreate the agent as a managed AgentCore Harness.
  It resolves the existing resources, configures the model, support prompt,
  memory retrieval and OAuth access to the Gateway, then verifies the deployed
  configuration. A recreated Harness receives a new ARN. Update the notebook
  role's invocation permissions for the new deployment before the final test.

What moves during migration
---------------------------
The Harness exposes the two tools published through the Gateway: warranty
lookup and web search. The Strands notebook also has local Python tools for
product information, returns and technical support. Those functions would
need to be published separately to make them available to the Harness.

For a warranty request, the agent calls the Gateway tool. The Gateway invokes
Lambda, which reads the serial number from DynamoDB. AgentCore Memory holds
customer interactions and preferences; DynamoDB holds the warranty record.

Classroom acceptance test
-------------------------
Ask: "Check the warranty for ABC12345678. Give the expiry date as YYYY-MM-DD."

With the lab's seeded record, the expected product is SmartPhone Pro Max 128GB
and the expiry date is 2025-01-15. In the Harness test, look for a successful
LambdaTarget___check_warranty_status tool call as well as the correct date.
The notebook prints "Managed warranty demo passed." when both checks pass.
