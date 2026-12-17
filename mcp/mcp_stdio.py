"""Local, single-client MCP stdio transport for hosts without the MCP SDK."""

import inspect
import json
import sys
from types import UnionType
from typing import Literal, get_args, get_origin, get_type_hints

from . import __version__


PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
SCALAR_TYPES = {str: "string", int: "integer", bool: "boolean", type(None): "null"}


def input_schema(annotation):
    origin = get_origin(annotation)
    args = get_args(annotation)
    if origin is Literal:
        return {"enum": list(args)}
    if origin is UnionType:
        return {"anyOf": [input_schema(option) for option in args]}
    if origin is list:
        return {"type": "array", "items": input_schema(args[0])}
    if origin is dict and args:
        return {"type": "object", "additionalProperties": input_schema(args[1])}
    return {"type": "object" if annotation is dict else SCALAR_TYPES[annotation]}


class StdioServer:
    def __init__(self, name):
        self.name = name
        self.tools = {}
        self.initialized = False

    def tool(self):
        def register(function):
            hints = get_type_hints(function)
            parameters = inspect.signature(function).parameters
            properties = {}
            required = []
            for name, parameter in parameters.items():
                properties[name] = input_schema(hints[name])
                if parameter.default is inspect.Parameter.empty:
                    required.append(name)
                else:
                    properties[name]["default"] = parameter.default
            self.tools[function.__name__] = (function, {
                "name": function.__name__,
                "description": inspect.getdoc(function),
                "inputSchema": {
                    "type": "object",
                    "properties": properties,
                    "required": required,
                    "additionalProperties": False,
                },
            })
            return function
        return register

    def respond(self, request):
        response = {"jsonrpc": "2.0", "id": request.get("id") if isinstance(request, dict) else None}
        if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
            return self.error(response, -32600, "Invalid Request")
        if "id" not in request:
            return None

        method = request["method"]
        params = request.get("params", {})
        if not isinstance(params, dict):
            return self.error(response, -32602, "Parameters must be an object")

        if method == "initialize":
            version = params.get("protocolVersion")
            self.initialized = True
            result = {
                "protocolVersion": version if version in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": self.name, "version": __version__},
            }
        elif method == "ping":
            result = {}
        elif not self.initialized:
            return self.error(response, -32002, "Server not initialized")
        elif method == "tools/list":
            result = {"tools": [schema for _, schema in self.tools.values()]}
        elif method == "tools/call":
            name = params.get("name")
            arguments = params.get("arguments", {})
            if not isinstance(name, str) or name not in self.tools or not isinstance(arguments, dict):
                return self.error(response, -32602, "Unknown tool or invalid arguments")
            function, _ = self.tools[name]
            try:
                inspect.signature(function).bind(**arguments)
            except TypeError as exc:
                return self.error(response, -32602, str(exc))
            try:
                output = function(**arguments)
                result = {"content": [{"type": "text", "text": json.dumps(output, ensure_ascii=False)}]}
            except Exception as exc:
                result = {"isError": True, "content": [{"type": "text", "text": str(exc)}]}
        else:
            return self.error(response, -32601, "Method not found")
        return {**response, "result": result}

    @staticmethod
    def error(response, code, message):
        return {**response, "error": {"code": code, "message": message}}

    def run(self):
        for line in sys.stdin.buffer:
            try:
                response = self.respond(json.loads(line))
            except (ValueError, UnicodeError):
                response = self.error({"jsonrpc": "2.0", "id": None}, -32700, "Parse error")
            if response is not None:
                sys.stdout.buffer.write((json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8"))
                sys.stdout.buffer.flush()
