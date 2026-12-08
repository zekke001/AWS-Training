FIRST AGENT WITH STRANDS
========================

FirstAgentWithStrands(1).ipynb is a hands-on introduction to the Strands
Agents SDK. It starts with a single prompt, then changes the model, adds
local Python tools and invokes tools on a remote Model Context Protocol
(MCP) server. It is useful for classroom demonstrations and for isolating
model, tool and connectivity problems one step at a time.

The agent loop runs in the notebook's Python kernel. Amazon Bedrock provides
model inference, DDGS supplies web search, and Investember supplies remote
MCP tools. The exercises use the notebook's AWS credentials and do not
require an AgentCore Harness or its execution role.

Before you start
----------------
Open the notebook in a fresh Python kernel with AWS credentials, permission
to invoke the selected Bedrock inference profiles, and internet access for
package installation, DDGS and Investember. The notebook targets us-east-1
(Northern Virginia). If you are using another AWS account, set
EXPECTED_ACCOUNT to that account's ID in the account verification cell.

Run the cells from top to bottom in the same kernel. Each stage creates or
replaces an agent with the model and tools needed for that stage, so rerun
the relevant setup cells after a kernel restart.

Walkthrough
-----------

01. Install and check the Python environment.
    The first code cell installs Strands Agents 1.69.0, Strands Agents Tools
    0.8.12 and Boto3. It also sets Pillow and nvidia-ml-py3 constraints for
    the existing AutoGluon environment. pip check reports dependency issues
    across the whole kernel environment. The saved output includes unrelated
    Dash dependency notices.

02. Verify the AWS identity and Region.
    Configure the Boto3 default session for us-east-1 and call STS
    GetCallerIdentity. The cell prints the caller ARN and Region and stops
    if the caller belongs to a different account.

03. Stage 1 and Test 1. Create a minimal agent and send one prompt.
    The code explicitly selects Nova 2 Lite (us.amazon.nova-2-lite-v1:0).
    The setup message confirms agent construction. The joke prompt then
    tests that the notebook can invoke the model and display a response.

04. Stage 2 and Test 2. Compare another model.
    Create a fresh agent with Nova Pro (us.amazon.nova-pro-v1:0). The test
    asks for a typical Greek recipe and shows the model's response. The
    saved run contains a refusal, so this is a demonstration of invocation
    and model behaviour, with no fixed expected recipe.

05. Stage 3. Expose a Python function as a tool.
    Register calculate_square as calculate-square with the @tool decorator.
    The function accepts positive integers and rejects other input. The
    setup cell prints the registered tool name.

06. Stage 3.1 and Test 3. Verify both the function and the tool call.
    Create a dedicated square_agent using Nova 2 Lite with streaming
    disabled. A Python assertion checks that squaring 3 returns 9. The
    agent exercises then ask the model to use the tool for 3 and 5. The
    saved results show tool calls and answers of 9 and 25.

07. Stage 4. Install search support and register three local tools.
    The install cell requests strands-agents-tools and DDGS. The agent
    code uses local calculate_square and multiply functions and wraps
    DDGS as web_search, capped at three results. It creates a Nova 2 Lite
    agent with streaming disabled and prints the tool names.

08. Test 4. Verify arithmetic and web search.
    The first prompt checks that 17 x 24 returns 408. The second looks up
    the English Wikipedia page for Neil Young and should return its URL.
    The first prompt in the supplied source still says "Use calculator".
    For a repeatable demonstration, change it to
    "Use the multiply tool with a=17 and b=24. Show the result."
    The saved output already shows a successful multiply call.

09. Stage 5. Discover tools on the remote MCP server.
    Create a Streamable HTTP client for https://investember.com/api/mcp
    and open it without supplying credentials. List the tools advertised
    to that client, print their names and close the test session. Discovery
    confirms the connection and the advertised capabilities. The next
    exercises check whether individual calls succeed.

10. Test 5. Retrieve seven days of crypto sentiment.
    Reopen the MCP session, locate get_market_sentiment and make a direct
    call with index="crypto" and days=7. Print the raw tool result, then
    add the discovered tool to a Strands agent while the session is open.
    The agent is asked to report the latest index, date and category and
    format the returned history in a table with a source link. Values
    depend on the response at execution time.

11. Economic calendar test. Turn tool data into a readable list of links.
    Reopen the session and call get_economic_calendar directly with an
    empty argument object to use the server defaults. Decode the JSON
    from the response's text block into calendar_data. The display shows
    the date range, time zone and number of unique links, followed by
    clickable links labelled with the country and event name. This cell
    formats the MCP response in Python without invoking a Bedrock model.

When following the notebook, use these descriptions for the executable
cells. Some Markdown captions still refer to default model selection, a
packaged calculator or interactive calendar arguments. The supplied code
uses an explicit model, a local multiply tool and default calendar
arguments.
