import Foundation
import SimToolCore
import SimToolOperations

/// What a tool run gets besides its arguments: the operations' context
/// (project, progress, notes) and what only the MCP layer knows.
public struct MCPToolContext: Sendable {
    public var operation: OperationContext
    /// The seconds a call waits before it answers with a job (`--wait`).
    public var waitBudget: TimeInterval
    /// This session's jobs, for `project_status`.
    public var jobs: @Sendable () -> [MCPJobSummary]

    public init(operation: OperationContext, waitBudget: TimeInterval = 45, jobs: @escaping @Sendable () -> [MCPJobSummary] = { [] }) {
        self.operation = operation
        self.waitBudget = waitBudget
        self.jobs = jobs
    }

    public var project: ProjectContext { operation.project }
    /// A step of a long call, for the client.
    public var progress: @Sendable (String) -> Void { operation.progress }
    /// A line for the answer's notes.
    public var note: @Sendable (String) -> Void { operation.note }
}

/// A job as `project_status` lists it.
public struct MCPJobSummary: Sendable, Equatable {
    public var id: String
    public var tool: String
    public var running: Bool
    public var elapsedSeconds: Int

    public init(id: String, tool: String, running: Bool, elapsedSeconds: Int) {
        self.id = id
        self.tool = tool
        self.running = running
        self.elapsedSeconds = elapsedSeconds
    }
}

/// One tool, declared: its schema, and the function that runs it. A tool
/// follows parse → request → execute — `run` reads `MCPArguments` into a
/// request with a pure function (what tests target), then hands it to an
/// operation.
public struct MCPToolDefinition: Sendable {
    public enum Exposure: Sendable {
        /// Offered by default.
        case core
        /// Offered with `--all-tools`.
        case extended
    }

    /// The parameter a long-running tool takes besides its own.
    public static let waitParameter = "waitSeconds"

    public var name: String
    public var title: String
    public var summary: String
    /// More than the summary says: the help text of a tool's behaviour.
    public var details: String
    public var annotations: MCPToolAnnotations
    public var exposure: Exposure
    /// Takes `waitSeconds`: runs for minutes, so a call routinely outlives the
    /// wait budget and answers with a job.
    public var longRunning: Bool
    public var parameters: [MCPParameter]
    /// What the project says of the tool: "talks to the server at …", "the
    /// server is not running".
    public var projectNotes: @Sendable (ProjectContext) -> [String]
    public var run: @Sendable (MCPArguments, MCPToolContext) async throws -> MCPToolOutput

    public init(
        name: String,
        title: String,
        summary: String,
        details: String = "",
        annotations: MCPToolAnnotations,
        exposure: Exposure = .core,
        longRunning: Bool = false,
        parameters: [MCPParameter] = [],
        projectNotes: @escaping @Sendable (ProjectContext) -> [String] = { _ in [] },
        run: @escaping @Sendable (MCPArguments, MCPToolContext) async throws -> MCPToolOutput
    ) {
        self.name = name
        self.title = title
        self.summary = summary
        self.details = details
        self.annotations = annotations
        self.exposure = exposure
        self.longRunning = longRunning
        self.parameters = parameters
        self.projectNotes = projectNotes
        self.run = run
    }

    /// The tool as `tools/list` describes it, for this project.
    public func tool(project: ProjectContext, waitBudget: TimeInterval) -> MCPTool {
        var properties: [String: JSONValue] = [:]
        var required: [String] = []
        for parameter in parameters {
            properties[parameter.name] = parameter.schema(project: project)
            if parameter.required { required.append(parameter.name) }
        }
        if longRunning {
            properties[Self.waitParameter] = .object([
                "type": .string("number"),
                "description": .string("Seconds this call waits for the answer before it answers with a job to wait for with job_wait instead (default \(Int(waitBudget)))."),
            ])
        }
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        schema["additionalProperties"] = .bool(false)
        return MCPTool(
            name: name,
            title: title,
            description: description(project: project, waitBudget: waitBudget),
            inputSchema: .object(schema),
            annotations: annotations == MCPToolAnnotations() ? nil : annotations
        )
    }

    func description(project: ProjectContext, waitBudget: TimeInterval) -> String {
        var parts = [summary]
        if !details.isEmpty { parts.append(details) }
        parts += projectNotes(project).filter { !$0.isEmpty }
        if longRunning {
            parts.append("A run longer than \(Int(waitBudget)) s answers with a job id for job_wait.")
        }
        return parts.joined(separator: "\n\n")
    }
}
