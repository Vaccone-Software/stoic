#if STOIC_LINT
import SwiftSyntax

extension ExprSyntax {
    var referencedName: String? {
        if let reference = self.as(DeclReferenceExprSyntax.self) {
            return reference.baseName.text
        }
        if let specialized = self.as(GenericSpecializationExprSyntax.self) {
            return specialized.expression.referencedName
        }
        return nil
    }

    var trailingName: String? {
        if let reference = self.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
        if let member = self.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
        if let call = self.as(FunctionCallExprSyntax.self) { return call.calledExpression.trailingName }
        if let specialized = self.as(GenericSpecializationExprSyntax.self) { return specialized.expression.trailingName }
        if let force = self.as(ForceUnwrapExprSyntax.self) { return force.expression.trailingName }
        if let chained = self.as(OptionalChainingExprSyntax.self) { return chained.expression.trailingName }
        if let tuple = self.as(TupleExprSyntax.self), tuple.elements.count == 1, let only = tuple.elements.first {
            return only.expression.trailingName
        }
        return nil
    }

    var strippingEffects: ExprSyntax {
        if let awaited = self.as(AwaitExprSyntax.self) { return awaited.expression.strippingEffects }
        if let tried = self.as(TryExprSyntax.self) { return tried.expression.strippingEffects }
        if let tuple = self.as(TupleExprSyntax.self), tuple.elements.count == 1, let only = tuple.elements.first,
            only.label == nil
        {
            return only.expression.strippingEffects
        }
        return self
    }
}

extension FunctionCallExprSyntax {
    var memberCall: (base: ExprSyntax, name: String)? {
        guard let member = calledExpression.as(MemberAccessExprSyntax.self), let base = member.base else {
            return nil
        }
        return (base, member.declName.baseName.text)
    }

    func argument(labeled label: String) -> ExprSyntax? {
        arguments.first { $0.label?.text == label }?.expression
    }

    var closures: [ClosureExprSyntax] {
        var result = arguments.compactMap { $0.expression.as(ClosureExprSyntax.self) }
        if let trailingClosure { result.append(trailingClosure) }
        result += additionalTrailingClosures.map(\.closure)
        return result
    }

    var hasClosure: Bool { trailingClosure != nil || !closures.isEmpty }
}

extension DeclModifierListSyntax {
    func contains(_ keyword: Keyword) -> Bool {
        contains { $0.name.tokenKind == .keyword(keyword) }
    }
}

#endif
