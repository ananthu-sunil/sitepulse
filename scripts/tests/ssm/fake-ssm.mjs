// Fake AWS Systems Manager endpoint for testing the PowerShell in docs/ec2-bootstrap.md.
// It never contacts AWS. The AWS CLI is pointed at it with AWS_ENDPOINT_URL.
//
//   node fake-ssm.mjs <request-log-file> <port-file>      (scenario from FAKE_SSM_SCENARIO)
//
// Scenarios:
//   success         lookup fails once (InvocationDoesNotExist), then InProgress, then Success
//   failed          ... then Failed (exit code 1, text on standard error)
//   timedout        ... then TimedOut
//   stuck           lookup fails once, then InProgress forever
//   never-found     every lookup fails with InvocationDoesNotExist
//   lookup-denied   every lookup fails with AccessDeniedException
//   send-fails      SendCommand fails with AccessDeniedException
//   empty-id        SendCommand succeeds but returns no CommandId
import http from "node:http";
import fs from "node:fs";

const logFile = process.argv[2];
const portFile = process.argv[3];
const scenario = process.env.FAKE_SSM_SCENARIO || "success";
const COMMAND_ID = "11111111-2222-3333-4444-555555555555";
const INSTANCE_ID = "i-0123456789abcdef0";
let lookups = 0;
fs.writeFileSync(logFile, "");

const invocation = (status, code, stderr) => ({
  CommandId: COMMAND_ID,
  InstanceId: INSTANCE_ID,
  Status: status,
  ResponseCode: code,
  StandardOutputContent: status === "Success" ? "[bootstrap] Bootstrap complete. Nothing was pulled or deployed.\n" : "",
  StandardErrorContent: stderr || "",
});

const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    const target = (req.headers["x-amz-target"] || "").replace("AmazonSSM.", "");
    fs.appendFileSync(logFile, JSON.stringify({ target, body: body ? JSON.parse(body) : null }) + "\n");

    const reply = (status, payload) => {
      res.writeHead(status, { "Content-Type": "application/x-amz-json-1.1" });
      res.end(JSON.stringify(payload));
    };
    const error = (type, message) => reply(400, { __type: type, message });

    if (target === "DescribeInstanceInformation") {
      return reply(200, {
        InstanceInformationList: [{ InstanceId: INSTANCE_ID, PingStatus: "Online", PlatformName: "Amazon Linux", PlatformVersion: "2023" }],
      });
    }

    if (target === "SendCommand") {
      if (scenario === "send-fails") {
        return error("AccessDeniedException", "User is not authorized to perform: ssm:SendCommand");
      }
      if (scenario === "empty-id") {
        return reply(200, { Command: { Status: "Pending" } });
      }
      return reply(200, { Command: { CommandId: COMMAND_ID, Status: "Pending" } });
    }

    if (target === "GetCommandInvocation") {
      lookups += 1;
      if (scenario === "lookup-denied") {
        return error("AccessDeniedException", "User is not authorized to perform: ssm:GetCommandInvocation");
      }
      if (scenario === "never-found" || lookups === 1) {
        return error("InvocationDoesNotExist", "The command invocation does not exist yet");
      }
      if (scenario === "stuck" || lookups === 2) {
        return reply(200, invocation("InProgress", -1));
      }
      if (scenario === "failed") {
        return reply(200, invocation("Failed", 1, "[bootstrap] ERROR: simulated failure\n"));
      }
      if (scenario === "timedout") {
        return reply(200, invocation("TimedOut", -1));
      }
      return reply(200, invocation("Success", 0));
    }

    return error("UnknownOperation", target);
  });
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portFile, String(server.address().port));
});
