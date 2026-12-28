// CI host tool only: use Xcode's bundled parser, no package/network dependency.
import Foundation
import SwiftParser
import SwiftSyntax

struct Issue: Codable { let line: Int; let code: String }
struct Report: Codable { let status: String; let findings: [Issue] }

func sensitive(_ name: String) -> Bool {
    let normalized = name.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    return ["authkey", "authkeyhex", "defaultauthkeyhex", "sampleauthkey", "getseedauthkey",
            "apikey", "accesstoken", "refreshtoken", "password", "passwd", "clientsecret"].contains(normalized)
}

func literal(_ expression: ExprSyntax) -> String? {
    if let string = expression.as(StringLiteralExprSyntax.self) { return string.representedLiteralValue }
    if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1,
       let inner = tuple.elements.first { return literal(inner.expression) }
    if let sequence = expression.as(SequenceExprSyntax.self) {
        let parts = Array(sequence.elements)
        if parts.count >= 3 && parts.count % 2 == 1 {
            var value = ""
            for i in parts.indices {
                if i % 2 == 1 {
                    guard parts[i].as(BinaryOperatorExprSyntax.self)?.operator.text == "+" else { return nil }
                } else {
                    guard let part = literal(parts[i]), value.utf8.count + part.utf8.count <= 4096 else { return nil }
                    value += part
                }
            }
            return value
        }
    }
    if let call = expression.as(FunctionCallExprSyntax.self),
       call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "String" {
        let args = Array(call.arguments)
        if args.count == 2, args[0].label?.text == "repeating", args[1].label?.text == "count",
           let text = literal(args[0].expression),
           let count = args[1].expression.as(IntegerLiteralExprSyntax.self)?.representedLiteralValue,
           count >= 0, count <= 512, text.utf8.count * count <= 4096 {
            return String(repeating: text, count: count)
        }
    }
    return nil
}

func byteValue(_ expression: ExprSyntax) -> [UInt8]? {
    if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1, let inner = tuple.elements.first {
        return byteValue(inner.expression)
    }
    if let array = expression.as(ArrayExprSyntax.self) {
        guard array.elements.count <= 4096 else { return nil }
        var bytes: [UInt8] = []
        for element in array.elements {
            guard let number = element.expression.as(IntegerLiteralExprSyntax.self)?.representedLiteralValue,
                  number >= 0 && number <= 255 else { return nil }
            bytes.append(UInt8(number))
        }
        return bytes
    }
    if let member = expression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "utf8",
       let base = member.base, let value = literal(base), value.utf8.count <= 4096 { return Array(value.utf8) }
    guard let call = expression.as(FunctionCallExprSyntax.self) else { return nil }
    let spelling = call.calledExpression.tokens(viewMode: .sourceAccurate).map(\.text)
    let constructors: [[String]] = [["Data"], ["Foundation", ".", "Data"], ["Array"], ["Array", "<", "UInt8", ">"],
        ["Swift", ".", "Array", "<", "UInt8", ">"], ["[", "UInt8", "]"], ["[", "Swift", ".", "UInt8", "]"]]
    guard constructors.contains(spelling) else { return nil }
    let arguments = Array(call.arguments)
    if arguments.count == 1 { return byteValue(arguments[0].expression) }
    if arguments.count == 2, arguments[1].label?.text == "count",
       let count = arguments[1].expression.as(IntegerLiteralExprSyntax.self)?.representedLiteralValue,
       count >= 0 && count <= 4096 {
        if arguments[0].label?.text == "repeating",
           let value = arguments[0].expression.as(IntegerLiteralExprSyntax.self)?.representedLiteralValue,
           value >= 0 && value <= 255 { return Array(repeating: UInt8(value), count: count) }
        if arguments[0].label?.text == "bytes", let value = byteValue(arguments[0].expression), count <= value.count {
            return Array(value.prefix(count))
        }
    }
    return nil
}

final class Policy: SyntaxVisitor {
    var findings: [Issue] = []
    var scopes: [Set<String>] = [[]]
    let synthetic: Bool
    let converter: SourceLocationConverter
    init(tree: SourceFileSyntax, synthetic: Bool) {
        self.synthetic = synthetic
        converter = SourceLocationConverter(fileName: "source", tree: tree)
        super.init(viewMode: .sourceAccurate)
    }
    func emit(_ node: some SyntaxProtocol, _ code: String) {
        findings.append(Issue(line: converter.location(for: node.positionAfterSkippingLeadingTrivia).line, code: code))
    }
    func material(_ expression: ExprSyntax, name: String) {
        guard sensitive(name) else { return }
        if let value = literal(expression) {
            if ["<REDACTED>", "REDACTED", "<redacted>"].contains(value) { return }
            if synthetic && ["", "invalid", String(repeating: "ab", count: 16), String(repeating: "z", count: 32)].contains(value) { return }
            emit(expression, "CREDENTIAL_LITERAL")
        } else if let bytes = byteValue(expression), !bytes.isEmpty {
            if synthetic && bytes.count == 16 && (bytes.allSatisfy({ $0 == 0 }) || bytes.allSatisfy({ $0 == 0xab })) { return }
            emit(expression, "CREDENTIAL_LITERAL")
        }
    }

    func tainted(_ expression: ExprSyntax) -> Bool {
        if let reference = expression.as(DeclReferenceExprSyntax.self) {
            return sensitive(reference.baseName.text) || scopes.last!.contains(reference.baseName.text)
        }
        if let member = expression.as(MemberAccessExprSyntax.self) {
            if ["count", "isEmpty"].contains(member.declName.baseName.text) { return false }
            if sensitive(member.declName.baseName.text) { return true }
        }
        if let subscriptCall = expression.as(SubscriptCallExprSyntax.self),
           subscriptCall.arguments.contains(where: { literal($0.expression).map(sensitive) ?? false }) { return true }
        if let sequence = expression.as(SequenceExprSyntax.self), sequence.elements.contains(where: {
            ["==", "!=", "<", ">", "<=", ">="].contains($0.as(BinaryOperatorExprSyntax.self)?.operator.text ?? "")
        }) { return false }
        if let call = expression.as(FunctionCallExprSyntax.self) {
            let function = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ?? ""
            if ["Bool", "strlen"].contains(function) { return false }
            if ["ownerCredential", "explicitAuthKey"].contains(function) { return true }
            if function == "getenv" && call.arguments.contains(where: { literal($0.expression).map(sensitive) ?? false }) { return true }
        }
        return Syntax(expression).children(viewMode: .sourceAccurate).contains { taintedNode($0) }
    }
    func taintedNode(_ node: Syntax) -> Bool {
        if let expression = node.as(ExprSyntax.self) { return tainted(expression) }
        return node.children(viewMode: .sourceAccurate).contains { taintedNode($0) }
    }
    override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind {
        scopes.append(scopes.last!); return .visitChildren
    }
    override func visitPost(_ node: CodeBlockSyntax) { scopes.removeLast() }
    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings {
            if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
               let value = binding.initializer?.value {
                material(value, name: name)
                if sensitive(name) || tainted(value) { scopes[scopes.count - 1].insert(name) }
                else { scopes[scopes.count - 1].remove(name) }
            }
        }
        return .visitChildren
    }
    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        if elements.count == 3, elements[1].is(AssignmentExprSyntax.self) {
            let name = elements[0].as(DeclReferenceExprSyntax.self)?.baseName.text
                ?? elements[0].as(MemberAccessExprSyntax.self)?.declName.baseName.text ?? ""
            material(elements[2], name: name)
            if sensitive(name) || tainted(elements[2]) { scopes[scopes.count - 1].insert(name) }
        }
        return .visitChildren
    }
    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        if let value = node.defaultValue?.value {
            material(value, name: node.firstName.text)
            if let name = node.secondName?.text { material(value, name: name) }
        }
        return .visitChildren
    }
    override func visit(_ node: DictionaryElementSyntax) -> SyntaxVisitorContinueKind {
        if let key = literal(node.key) { material(node.value, name: key) }
        return .visitChildren
    }
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        for argument in node.arguments {
            if let label = argument.label?.text { material(argument.expression, name: label) }
        }
        let member = node.calledExpression.as(MemberAccessExprSyntax.self)
        let name = member?.declName.baseName.text ?? node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ?? ""
        let sinks = ["print", "debugPrint", "log", "debug", "info", "notice", "warning", "error", "critical"]
        if sinks.contains(name) && node.arguments.contains(where: { tainted($0.expression) }) {
            emit(node, "CREDENTIAL_LOG_FLOW")
        }
        return .visitChildren
    }
}

@main struct SwiftCredentialGuard {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let synthetic = args.first == "--synthetic"
        guard args.count == (synthetic ? 2 : 1), let path = args.last,
              let source = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("{\"status\":\"FAIL\",\"findings\":[{\"line\":0,\"code\":\"SOURCE_READ_FAILED\"}]}"); exit(1)
        }
        let tree = Parser.parse(source: source)
        let policy = Policy(tree: tree, synthetic: synthetic)
        if tree.hasError { policy.findings.append(Issue(line: 0, code: "SOURCE_PARSE_FAILED")) }
        else { policy.walk(tree) }
        let report = Report(status: policy.findings.isEmpty ? "PASS" : "FAIL", findings: policy.findings)
        if let encoded = try? JSONEncoder().encode(report), let text = String(data: encoded, encoding: .utf8) { print(text) }
        else { print("{\"status\":\"FAIL\",\"findings\":[]}"); exit(1) }
        exit(policy.findings.isEmpty ? 0 : 1)
    }
}
