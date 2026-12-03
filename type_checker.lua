local Node = require('node')
local util = require('util')
local Type = require('type')
local Operand = require('operand')
local Diagnostics = require("diagnostics")
local Message = require("message")
local CE_Analyzer = require("CE_Analyzer")
local Type_Checker = {}


function Type_Checker.type_check(ast, symbol_table)
    local base = Type.base
    local pointer = Type.pointer
    local array = Type.array
    local func = Type.func
    local struct = Type.struct
    local union = Type.union
    local enum = Type.enum
    local to_string = Type.to_string
    local to_string_pretty = Type.to_string_pretty
    local same_type_chain = Type.same_type_chain
    local is_base_type = Type.is_base_type
    local get_symbol = symbol_table.get_symbol
    local add_symbol = symbol_table.add_symbol
    local new_scope = symbol_table.new_scope
    local exit_scope = symbol_table.exit_scope

    local NODE_TYPES = Node.NODE_TYPES
    local node_check = Node.node_check

    local included_standard_functions = {}

    function check_program(n)
        for _, child in ipairs(n) do
            build_type(child)
        end

        return n
    end

    function check_typedef(n)
        local type = base(n.specifier.type_specifier.kind)
        get_symbol(n.declarator.id.id, symbol_table.ordinary).type = type
    end

    function fill_array_dimensions(target_type, initializer_type)
        while(target_type ~= nil and initializer_type ~= nil) do
            if(target_type.kind == Type.KINDS["ARRAY"] and initializer_type.kind == Type.KINDS["ARRAY"] and target_type.length == -1) then
                target_type.length = initializer_type.length
            end

            target_type = target_type.points_to
            initializer_type = initializer_type.points_to
        end
    end

    function check_struct_or_union_type(n)
        local lua_type = type -- messy
        if(n.declaration) then
            local type = nil
            if(n.is_struct) then
                type = struct(n.id and n.id.id or "anon_struct")
            else
                type = union(n.id and n.id.id or "anon_union")
            end
            n.value_type = type
            if(n.id) then
                add_symbol(n.id.id, {type = type}, symbol_table.tag)
            end
            for _, child in ipairs(n.declaration) do
                local base_type = nil
                    if(node_check(child.type_specifier.kind, "STRUCT_OR_UNION_SPECIFIER")) then
                        if(child.type_specifier.kind.id) then
                            base_type = get_symbol(child.type_specifier.kind.id.id, symbol_table.tag).type
                        else
                            check_struct_or_union_type(child.type_specifier.kind)
                            base_type = child.type_specifier.kind.value_type
                        end
                    else
                        base_type = base(child.type_specifier.kind)
                    end
                for _, element in ipairs(child) do
                    assert(node_check(element, "DECLARATOR"), "Expected DECLARATOR")
                    
                    local member_type = {type=build_declarator(element, base_type)}
                    type.members[element.direct_declarator.id.id] = member_type
                    table.insert(type.members, member_type)
                end
            end
        else
            n.value_type = get_symbol(n.id.id, symbol_table.tag).type
        end
        --n.handle = get_symbol(n.id.id, symbol_table.tag)
    end

    function check_enum_type(n)
        
        if(n.declaration) then
            local type = enum(n.id.id) -- When the enum specifier was parsed, an id field was assigned as a sibling to the declaration field
            for i, value in ipairs(n.declaration) do
                local identifier = value.id
                local value = value.value or i - 1
                type.members[identifier.id] = {type=base({kind="INT", is_signed=true})}
                type.members[identifier.id].place = Operand:new("i", value)
                add_symbol(identifier.id, type.members[identifier.id], symbol_table.ordinary)
            end
            add_symbol(n.id.id, {type = type}, symbol_table.tag)
        end
        n.value_type = base({kind="INT", is_signed=true})

        n.handle = get_symbol(n.id.id, symbol_table.tag)
    end

    function build_type(n)
        local base_type = nil
        if(node_check(n.specifier.type_specifier.kind, "STRUCT_OR_UNION_SPECIFIER")) then
            check_struct_or_union_type(n.specifier.type_specifier.kind)
            base_type = n.specifier.type_specifier.kind.value_type
        elseif(node_check(n.specifier.type_specifier.kind, "ENUM_SPECIFIER")) then
            check_enum_type(n.specifier.type_specifier.kind)
            base_type = n.specifier.type_specifier.kind.value_type
        else
            if(not Type.BASE_KINDS[string.upper(n.specifier.type_specifier.kind[1])]) then
                base_type = get_symbol(n.specifier.type_specifier.kind[1], symbol_table.ordinary).type
            else
                -- if type is unsigned, convert to the proper format (an explicit is_signed field) --> moved to within the base function
                base_type = base(n.specifier.type_specifier.kind)
            end
        end
        n.value_type = base_type

        for _, declarator in ipairs(n.declarators) do
            declarator.value_type = build_declarator(declarator, base_type)

            if(declarator.value_type.kind == Type.KINDS["VOID"]) then
                Diagnostics.submit(Message.error("Cannot declare a variable of type void", declarator.pos))
            end

            -- check if the initializer matches the declared type
            if(declarator.initializer) then
                if(node_check(declarator.initializer, "INITIALIZER_LIST")) then
                    if(declarator.value_type.length == -1) then
                        declarator.value_type.length = #declarator.initializer
                    end
                    -- checks whether the initializer list can be morphed into the target type
                    if(not match_initializer_list(declarator.initializer, declarator.value_type, get_implicit_cast)) then
                        
                        Diagnostics.submit(Message.error("Initializer list does not match the declared type", declarator.pos))
                    end

                    -- implicitly_cast_initializer_list(declarator.initializer, declarator.value_type)
                    -- find a way to implement this!

                    declarator.initializer.value_type = declarator.value_type
                    
                else
                    -- important
                    if(not can_coerce(check_initializer(declarator.initializer), declarator.value_type, true)) then
                        print(to_string_pretty(declarator.initializer.value_type), to_string_pretty(declarator.value_type))
                        Diagnostics.submit(Message.error("Initializer does not match the declared type", declarator.initializer.pos))
                    end
                    
                    if(declarator.initializer.value and node_check(declarator.initializer.value, "STRING_LITERAL")) then
                        if(declarator.value_type.kind == Type.KINDS["ARRAY"] and declarator.value_type.length == -1) then
                            declarator.value_type.length = #declarator.initializer.value.value + 1
                        else
                            -- I think I left this as a second clause to account for when the char array has a definite length
                            -- Some other code in IR depends on the value_length of a string literal initializer being an array, not a pointer
                            declarator.initializer.value_type = declarator.value_type
                        end
                    else
                        
                        -- if(declarator.initializer.value.type == Node.NODE_TYPES["CHARACTER"] and Type.INTEGRAL_TYPES[declarator.value_type.kind]) then
                        --     declarator.initializer.value.value = string.byte(declarator.initializer.value.value, 2, 2)
                        -- end

                        -- declarator.initializer.value_type = declarator.value_type
                    end
                    
                    -- int to long implicit type coercion (only uncomment if you're brave)
                    if(declarator.value_type.kind == Type.KINDS["LONG"] and declarator.initializer.value_type.kind == Type.KINDS["INT"]) then
                        declarator.initializer.value = get_implicit_cast(declarator.initializer.value, declarator.value_type)
                    end
                end
                if(n.specifier.storage_class.kind == "static") then
                    
                    local status = CE_Analyzer.get_status(declarator.initializer, true)
                    
                    if(status ~= CE_Analyzer.status_types["ICE"] and status ~= CE_Analyzer.status_types["ICE_LIST"] and status ~= CE_Analyzer.status_types["AC"]) then
                        Diagnostics.submit(Message.error("Initializers for static variables must be constant expressions", declarator.initializer.pos))
                    end
                end
            end

            -- register the variable in the symbol table
            -- every registered variable has a declarator
            
            if(n.is_function and not n.block) then
                -- prototype
                add_symbol(declarator.id.id, {type = declarator.value_type, is_prototype = true}, symbol_table.ordinary)
            else
                local potential_symbol = get_symbol(declarator.id.id, symbol_table.ordinary)
                if(potential_symbol) then
                    -- previous prototype
                    if(not potential_symbol.is_prototype and not potential_symbol.is_type_name) then
                        Diagnostics.submit(Message.error(string.format("Symbol '%s' is redefined", declarator.id.id), declarator.id.pos))
                    end
                    potential_symbol.type = declarator.value_type
                else
                    add_symbol(declarator.id.id, {type = declarator.value_type}, symbol_table.ordinary)
                end
            end
            declarator.handle = get_symbol(declarator.id.id, symbol_table.ordinary)
            -- else
            --     -- when declaring a struct, union, or enum type, the handle is the created tag symbol
            --     n.handle = get_symbol(n.specifier.type_specifier.kind.id.id, symbol_table.tag)
            -- end
        end

        

        -- for when a function is declared
        if(n.block) then
            new_scope(n.declarators[1].id.id)
            for _, parameter in ipairs(n.declarators[1].direct_declarator.parameter_list) do
                
                add_symbol(parameter.declarator.id.id, {type = parameter.value_type}, symbol_table.ordinary)
                parameter.handle = get_symbol(parameter.declarator.id.id, symbol_table.ordinary)
            end
            if(n.declarators[1].handle.type.parameter_types.is_variadic) then
                add_variadic_parameter(n.declarators[1].direct_declarator.parameter_list)
            end
            check_block(n.block)
            exit_scope()
        end



        return n.value_type
    end


    function add_variadic_parameter(parameter_list)
        local identifier_node = Node:new("IDENTIFIER")
        identifier_node.id = "va_args"
        add_symbol(identifier_node.id, {type=array(0, base("VOID"))}, symbol_table.ordinary)
        local symbol = get_symbol(identifier_node.id, symbol_table.ordinary)
        
        table.insert(parameter_list, {id=identifier_node, value_type=array(0, base("VOID")), handle=get_symbol(identifier_node.id, symbol_table.ordinary)})
    end

    function can_coerce_array_to_struct(initializer, n)
        if(not (initializer.value_type.kind == Type.KINDS["ARRAY"] and n.value_type.kind == Type.KINDS["STRUCT"])) then
            Diagnostics.submit(Message.error("Can only coerce array to struct", initializer.pos))
        end
        -- coerce array to struct
        for i, member in ipairs(n.value_type.members) do
            if(i > initializer.value_type.length) then
                break
            else
                if(not can_coerce(initializer[i].value_type, member.type, true)) then
                    print("cannot coerce array to struct: " .. to_string_pretty(initializer[i].value_type) .. " to " .. to_string_pretty(member.type))
                    return false
                end
            end
        end
        return true
    end

    local block_id = 0
    function next_block_id()
        local temp = block_id
        block_id = block_id + 1
        return temp
    end

    function check_block(n)
        new_scope("block_" .. next_block_id())
        for _, child in ipairs(n) do
            check_statement(child)
        end
        exit_scope()
    end


    function check_statement(n)
        if(node_check(n.child, "DECLARATION")) then
            build_type(n.child)
        elseif(node_check(n.child, "IF")) then
            check_if(n.child)
        elseif(node_check(n.child, "RETURN")) then
            check_return(n.child)
        elseif(node_check(n.child, "BLOCK")) then
            check_block(n.child)
        elseif(node_check(n.child, "FOR")) then
            check_for(n.child)
        elseif(node_check(n.child, "BREAK")) then
            -- nothing
        elseif(node_check(n.child, "CONTINUE")) then
            -- nothing
        elseif(node_check(n.child, "WHILE")) then
            check_while(n.child)
        elseif(node_check(n.child, "SWITCH")) then
            check_switch(n.child)
        elseif(node_check(n.child, "CASE")) then
            check_case(n.child)
        elseif(node_check(n.child, "DEFAULT")) then
            check_default(n.child)
        elseif(node_check(n.child, "ASM")) then
            check_asm(n.child)
        elseif(node_check(n.child, "EMPTY_STATEMENT")) then
            -- nothing
        elseif(node_check(n.child, "EXPRESSION")) then
            check_expression(n.child)
        elseif(node_check(n.child, "DO_WHILE")) then
            check_do_while(n.child)
        end
    end

    function check_do_while(n)
        check_statement(n.statement)
        check_expression(n.condition)
        if(not Type.INTEGRAL_TYPES[n.condition.value_type.kind]) then
            Diagnostics.submit(Message.error("The condition for a do-while statement must be an integral type", n.condition.pos))
        end
        
    end

    function check_asm(n)
        if(n.inputs) then
            check_asm_arguments(n.inputs)
        end
        if(n.outputs) then
            check_asm_arguments(n.outputs)
        end
    end

    function check_asm_arguments(n)
        for _, argument in ipairs(n.arguments) do
            argument.c_symbol.handle = symbol_table.get_symbol(argument.c_symbol.id, symbol_table.ordinary)
            assert(argument.c_symbol.handle ~= nil, "C symbol not found")
        end
    end
        



    function check_switch(n)
        if(not can_coerce(check_expression(n.condition), base("INT"))) then
            Diagnostics.submit(Message.error("The condition for a switch statement must be coercible to an int", n.condition.pos))
        end
        check_block(n.block)
    end

    function check_case(n)
        if(not can_coerce(check_primary_expression(n.value), base("INT"))) then
            Diagnostics.submit(Message.error("The value of a case statement must be coercible to an int", n.value.pos))
        end
        check_statement(n.statement)
    end

    function check_default(n)
        check_statement(n.statement)
    end

    function check_for(n)
        new_scope("for_loop_" .. next_block_id())
        if(n.initialization) then
            if(node_check(n.initialization, "DECLARATION")) then
                build_type(n.initialization)
            else
                check_expression(n.initialization)
            end
        end
        if(n.condition) then
            if(not can_coerce(check_expression(n.condition), base("INT"))) then
                Diagnostics.submit(Message.error("The condition for a for statement must be an int", n.condition.pos))
            end
        end
        check_statement(n.statement)
        if(n.update) then
            check_expression(n.update)
        end
        exit_scope()
    end

    function check_while(n)
        if(not can_coerce(check_expression(n.condition), base("INT"))) then
            print("while condition: " .. to_string_pretty(check_expression(n.condition).value_type))
            Diagnostics.submit(Message.error("The condition for a while statement must be an int", n.condition.pos))
        end
        check_statement(n.statement)
    end

    function check_if(n)
        if(not can_coerce(check_expression(n.condition), base("INT"))) then
            Diagnostics.submit(Message.error("The condition in an if statement must be an int", n.condition.pos))
        end
        check_statement(n.true_case)
        if(n.false_case) then
            check_statement(n.false_case)
        end
    end



    function check_return(n)
        if(n.value) then
            return check_expression(n.value)
        else
            local function_symbol_table = symbol_table.get_encompassing_function()
            local function_type = symbol_table.search_from_scope(function_symbol_table.parent, function_symbol_table.name, symbol_table.ordinary).type
            assert(function_type.kind == Type.KINDS["FUNCTION"], "Symbol is not a function") -- Should never happen
            if(not function_type.return_type.kind == Type.KINDS["VOID"]) then
                Diagnostics.submit(Message.error("Return statement must return a value in this function", n.pos))
            end
            return base("VOID")
        end
    end

    function array_coerce(type1, type2)
        -- builds a new synthetic type that is a result of the coersion of the array elements
        local result = array(0, nil)
        local start = result
        while(type1 ~= nil and type2 ~= nil) do
            if(type1.kind == Type.KINDS["ARRAY"] and type2.kind == Type.KINDS["ARRAY"]) then
                result.points_to = array(math.max(type1.length, type2.length),nil)
                type1 = type1.points_to
                type2 = type2.points_to
            elseif(can_coerce(type2, type1)) then
                result.points_to = type1
                break
            elseif(can_coerce(type1, type2)) then
                result.points_to = type2
                break
            else
                print("array coerce failed: " .. to_string(type1) .. " to " .. to_string(type2))
                return nil
            end

            result = result.points_to
        end
        return start.points_to
    end

    function get_type_chain_length(type)
        local length = 0
        while(type ~= nil) do
            length = length + 1
            type = type.points_to
        end

        return length
    end


    function can_coerce(type, target, allow_greater_target_length)
        allow_greater_target_length = allow_greater_target_length or false
        
        if(type.kind == Type.KINDS["POINTER"] and target.kind == Type.KINDS["POINTER"]) then
            return can_coerce(type.points_to, target.points_to, allow_greater_target_length)
        elseif(type.kind == Type.KINDS["ARRAY"] and target.kind == Type.KINDS["POINTER"]) then
            return can_coerce(type.points_to, target.points_to, allow_greater_target_length)
        elseif(type.kind == Type.KINDS["ARRAY"] and target.kind == Type.KINDS["ARRAY"]) then
            if((type.length < target.length and not allow_greater_target_length) or (type.length > target.length and not ((target.length == type.length - 1) or target.length < 0))) then
                return false
            end
            return can_coerce(type.points_to, target.points_to, allow_greater_target_length)
        elseif(Type.is_base_type(type) and Type.is_base_type(target)) then
            if(type.kind == Type.KINDS["STRUCT"] or type.kind == Type.KINDS["UNION"]) then
                if(target.kind == target.kind) then
                    return type.id == target.id
                else
                    return false
                end
            end
            if(type.kind == Type.KINDS["FUNCTION"] or target.kind == Type.KINDS["FUNCTION"]) then
                if(type.kind ~= target.kind) then
                    return false
                end

                if(#type.parameter_types ~= #target.parameter_types) then
                    return false
                end
                for i, param in ipairs(type.parameter_types) do
                    if(not can_coerce(param, target.parameter_types[i])) then
                        return false
                    end
                end

                local type_has_void = type.return_type.kind == Type.KINDS["VOID"]
                local target_has_void = target.return_type.kind == Type.KINDS["VOID"]

                if(not can_coerce(type.return_type, target.return_type) or type_has_void ~= target_has_void) then
                    return false
                end
            end
            
            return true
        else
            return false
        end
    end

    function match_initializer_list(n, target_type, coercion_function)
        
        assert(target_type.kind == Type.KINDS["ARRAY"] or target_type.kind == Type.KINDS["STRUCT"] or target_type.kind == Type.KINDS["UNION"], "Declared type must be an aggregate type")
        -- if((target_type.kind == Type.KINDS["ARRAY"] and target_type.length < #n) or (target_type.kind == Type.KINDS["STRUCT"] and #target_type.members < #n)) then
        --     return false
        -- end

        local can_coerce = function(type, target) return can_coerce(type, target, coercion_function) end

        if(target_type.kind == Type.KINDS["UNION"]) then
            for i, member in ipairs(target_type.members) do
                if(node_check(n[1], "INITIALIZER_LIST")) then
                    if(match_initializer_list(n[1], member.type, coercion_function)) then
                        return true
                    end
                else
                    if(can_coerce(check_initializer(n[1]), member.type)) then
                        if(not node_check(n[1].value, "STRING_LITERAL")) then -- make this work
                            n[1].value = coercion_function(n[1].value, member.type)
                        end
                        n[1].value_type = member.type
                        return true
                    end
                end
            end
            return false
        end

        for i, child in ipairs(n) do
            local same_type = nil
            if(node_check(child, "INITIALIZER_LIST")) then
                if(target_type.kind == Type.KINDS["STRUCT"]) then
                    same_type = match_initializer_list(child, target_type.members[i].type, coercion_function)
                else
                    same_type = match_initializer_list(child, target_type.points_to, coercion_function)
                end

            elseif(node_check(child, "INITIALIZER")) then
                if(target_type.kind == Type.KINDS["STRUCT"]) then
                    same_type = can_coerce(check_initializer(child), target_type.members[i].type)
                    -- print(to_string_pretty(child.value_type), to_string_pretty(target_type))
                    if(same_type and not node_check(child.value, "STRING_LITERAL")) then
                        n[i].value = coercion_function(child.value, target_type.members[i].type)
                    end
                else
                    same_type = can_coerce(check_initializer(child), target_type.points_to)
                    if(same_type and not node_check(child.value, "STRING_LITERAL")) then
                        n[i].value = coercion_function(child.value, target_type.points_to)
                    end
                end
            else
                Diagnostics.submit(Message.error("Invalid initializer", child.pos))
            end

            if(not same_type) then
                return false
            end
        end

        return true
    end

    function implicitly_cast_initializer_list(initializer_list, target_type)
        
    end

    function initializer_list_iterator(initializer_list)
        for _, child in ipairs(initializer_list) do

        end
    end

    function check_initializer(n)

        n.value_type = check_assignment_expression(n.value)
        -- print(n.value_type.kind, to_string_pretty(n.value_type))
        -- if(n.value_type.kind == Type.KINDS["ARRAY"]) then
        --     n.value_type = pointer(n.value_type.points_to)
        -- end
        -- n.value.value_type = n.value_type
        return n.value_type
    end

    function check_expression(n)
        for _, child in ipairs(n) do
            check_assignment_expression(child)
        end

        n.value_type = n[#n].value_type
        return n.value_type
    end


    function is_arithmetic_pointer_assignment(lhs_type, rhs_type, op)
        return lhs_type.kind == Type.KINDS["POINTER"] and Type.INTEGRAL_TYPES[rhs_type.kind] and (op == "+=" or op == "-=")
    end

    function check_assignment_expression(n)
        -- May not have a lhs or rhs
        if(node_check(n, "ASSIGNMENT")) then
            local lhs_type = check_ternary_expression(n.lhs)
            
            if(lhs_type.kind == Type.KINDS["ARRAY"]) then
                Diagnostics.submit(Message.error("Cannot assign values to an array", n.lhs.pos))
            end

            local rhs_type = check_assignment_expression(n.rhs)
            assert(lhs_type ~= nil and rhs_type ~= nil, "Assignment expression must have a lhs and rhs")
            
            if(not (can_coerce(rhs_type, lhs_type, true) or is_arithmetic_pointer_assignment(lhs_type, rhs_type, n.op))) then
                Diagnostics.submit(Message.error("Assignment types do not match", n.pos))
            end

            
            n.value_type = lhs_type
            n.rhs = get_implicit_cast(n.rhs, n.value_type)
        else
            n.value_type = check_ternary_expression(n)
        end

        return n.value_type
    end

    function check_ternary_expression(n)
        if(node_check(n, "TERNARY")) then
            
            check_logical_or_expression(n.condition)
            n.condition.value_type = decay(n.condition.value_type)
            check_assignment_expression(n.true_case)
            n.true_case.value_type = decay(n.true_case.value_type)
            check_logical_or_expression(n.false_case)
            n.false_case.value_type = decay(n.false_case.value_type)
            if(not can_coerce(n.false_case.value_type, n.true_case.value_type, true)) then
                Diagnostics.submit(Message.error("Ternary false and true case types do not match", n.pos))
            end
            n.value_type = n.true_case.value_type
        else
            n.value_type = check_logical_or_expression(n)
        end

        return n.value_type
    end

    function check_logical_or_expression(n)
        if(node_check(n, "LOGICAL_OR_EXPRESSION")) then
            for i=1, #n do
        
                if(not can_coerce(check_logical_and_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Logical or expression terms must be integral types", n[i].pos))
                end
            end
            n.value_type = base({is_signed=true, kind="INT"})
            return n.value_type
        else
            return check_logical_and_expression(n)
        end
    end


    function get_array_iterator(n)
        local i = 1

        return function()
            i = i + 1
            return n[i - 1], i - 1
        end

    end

    function check_logical_and_expression(n)
        if(node_check(n, "LOGICAL_AND_EXPRESSION")) then
            for i=1, #n do
                if(not can_coerce(check_inclusive_or_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Logical and expression terms must be integral_types", n[i].pos))
                end
            end

            n.value_type = base({is_signed=true, kind="INT"})
            return n.value_type
        else
            return check_inclusive_or_expression(n)
        end
    end

    function check_inclusive_or_expression(n)
        if(node_check(n, "INCLUSIVE_OR_EXPRESSION")) then
            for i=1, #n do
                if(not can_coerce(check_inclusive_xor_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Bitwise inclusive or expression terms must be integral types", n[i].pos))
                end
            end
            local largest_type = Type.get_largest_integral_type(get_array_iterator(n))
            n.value_type = util.deep_copy(largest_type)
            util.apply_to_iterator(get_array_iterator(n), function(term, i) n[i] = get_implicit_cast(term, n.value_type) end)
            return n.value_type
        else
            return check_inclusive_xor_expression(n)
        end
    end

    function check_inclusive_xor_expression(n)
        if(node_check(n, "INCLUSIVE_XOR_EXPRESSION")) then
            for i=1, #n do
                if(not can_coerce(check_inclusive_and_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Bitwise inclusive xor expression terms must be integral types", n[i].pos))
                end
            end
            local largest_type = Type.get_largest_integral_type(get_array_iterator(n))
            n.value_type = util.deep_copy(largest_type)
            util.apply_to_iterator(get_array_iterator(n), function(term, i) n[i] = get_implicit_cast(term, n.value_type) end)
            return n.value_type
        else
            return check_inclusive_and_expression(n)
        end
    end

    function check_inclusive_and_expression(n)
        if(node_check(n, "INCLUSIVE_AND_EXPRESSION")) then
            for i=1, #n do
                if(not can_coerce(check_equality_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Bitwise inclusive and expression terms must be integral types", n[i].pos))
                end
            end

            local kind = get_max_integral_kind(get_array_iterator(n))
            n.value_type = base({is_signed=is_signed(n), kind=Type.INVERTED_KINDS[kind]})
            util.apply_to_iterator(get_array_iterator(n), function(term, i) n[i] = get_implicit_cast(term, n.value_type) end)
            return n.value_type
        else
            return check_equality_expression(n)
        end
    end

    function check_equality_expression(n)
        if(node_check(n, "EQUALITY_EXPRESSION")) then
            for i=1, #n, 2 do
                local relational_type = check_relational_expression(n[i])
                if(not (Type.INTEGRAL_TYPES[relational_type.kind])) then
                    Diagnostics.submit(Message.error("Equality expression terms must be integral types", n[i].pos))
                end
            end
            
            
            local current_type = Type.compare_and_choose_largest_integral_type(n[1].value_type, n[3].value_type)
            n[1] = get_implicit_cast(n[1], current_type)
            n[3] = get_implicit_cast(n[3], current_type)
            current_type = base({is_signed=true, kind="INT"})
            for i = 5, #n, 2 do
                local largest = Type.compare_and_choose_largest_integral_type(current_type, n[i].value_type)
                n[i] = get_implicit_cast(n[i], largest)
            end

            n.value_type = base({is_signed=true, kind="INT"})
            return n.value_type
        else
            return check_relational_expression(n)
        end
    end


    function check_relational_expression(n)
        if(node_check(n, "RELATIONAL_EXPRESSION")) then
            for i=1, #n, 2 do
                if(not can_coerce(check_shift_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Relational expression terms must be ints", n[i].pos))
                end
            end

            if(n.is_pointer_comparison) then
                -- TODO: Handle pointer comparisons
            end

            local max_kind, signed
            local first_rank = Type.INTEGRAL_TYPE_DOMINANCE[n[1].value_type.kind]
            local second_rank = Type.INTEGRAL_TYPE_DOMINANCE[n[3].value_type.kind]
            if(first_rank > second_rank) then
                max_kind = n[1].value_type.kind
                signed = n[1].value_type.is_signed
            elseif(second_rank > first_rank) then
                max_kind = n[3].value_type.kind
                signed = n[3].value_type.is_signed
            else
                max_kind = n[1].value_type.kind
                signed = n[1].value_type.is_signed and n[3].value_type.is_signed
            end

            local max_type = base({is_signed=signed, kind=Type.INVERTED_KINDS[max_kind]})

            n[1] = get_implicit_cast(n[1], max_type)
            n[3] = get_implicit_cast(n[3], max_type)
            n[2].value_type = max_type

            -- higher terms
            local current_rank = Type.INTEGRAL_TYPE_DOMINANCE[Type.KINDS["INT"]]
            local current_signedness = true
            n.value_type = base({is_signed=true, kind="INT"})
            for i = 4, #n - 1, 2 do
                local other_rank = Type.INTEGRAL_TYPE_DOMINANCE[n[i + 1].value_type.kind]
                if(other_rank < current_rank) then
                    n[i + 1] = get_implicit_cast(n[i + 1], n.value_type)
                    n[i].value_type = n.value_type
                elseif(other_rank >= current_rank) then
                    n[i].value_type = n[i + 1].value_type
                end
            end

            
            return n.value_type
        else
            return check_shift_expression(n)
        end
    end

    function check_shift_expression(n)
        if(node_check(n, "SHIFT_EXPRESSION")) then
            for i=1, #n, 2 do
                if(not can_coerce(check_sum_expression(n[i]), base("INT"))) then
                    Diagnostics.submit(Message.error("Shift expression terms must be ints", n[i].pos))
                end
            end
            n.value_type = util.deep_copy(n[1].value_type)
            return n.value_type
        else
            return check_sum_expression(n)
        end
    end

    function is_long(n)
        for _, child in ipairs(n) do
            if(child.value_type and child.value_type.kind == Type.KINDS["LONG"]) then
                return true
            end
        end
        return false
    end

    function decay(type)
        if(type.kind == Type.KINDS["ARRAY"]) then
            return pointer(type.points_to)
        end
        return type
    end
    function check_sum_expression(n)
        if(node_check(n, "SUM_EXPRESSION")) then
            local pointer_type = nil
            for i=1, #n, 2 do
                local term = n[i]
                local term_type = check_term(term)
                term_type = decay(term_type)
                if(term_type.kind == Type.KINDS["POINTER"]) then
                    pointer_type = term_type
                elseif(not Type.INTEGRAL_TYPES[term_type.kind]) then
                    print("TERM TYPE: " .. term_type.kind)
                    Diagnostics.submit(Message.error("Sum expression term types must be either integral types or pointers", term.pos))
                end
            end
            if(pointer_type == nil) then
                local largest_type = Type.get_largest_integral_type(get_arithmetic_array_iterator(n))
                n.value_type = util.deep_copy(largest_type)
                util.apply_to_iterator(get_arithmetic_array_iterator(n), function(term, i) n[i] = get_implicit_cast(term, n.value_type) end)
            else
                n.value_type = pointer_type
            end
        else
            n.value_type = check_term(n)
        end

        return n.value_type
    end

    function is_signed(n)
        for _, child in ipairs(n) do
            -- value type is skipped if it is nil (in the case of operators like +/-)
            if(child.value_type and child.value_type.is_signed == true) then
                return true
            end
        end
        return false
    end

    function get_implicit_cast(n, target_type)
        if(Type.same_type_chain(n.value_type, target_type, true)) then
            return n
        end
        local cast_node = Node:new(Node.NODE_TYPES["CAST_EXPRESSION"])
        local expression_node = Node:new(Node.NODE_TYPES["EXPRESSION"])
        expression_node[1] = n
        expression_node.value_type = n.value_type
        cast_node.child = expression_node
        cast_node.value_type = target_type
        return cast_node
    end

    function check_term(n)
        if(node_check(n, "MULTIPLICATIVE_EXPRESSION")) then

            for i=1, #n, 2 do
                local factor = n[i]
                local factor_type = check_cast_expression(factor)
                if(not Type.INTEGRAL_TYPES[factor_type.kind]) then
                    Diagnostics.submit(Message.error("Can only multiply or divide by integral types", factor.pos))
                end
            end
            local largest_type = Type.get_largest_integral_type(get_arithmetic_array_iterator(n))
            n.value_type = util.deep_copy(largest_type)
            util.apply_to_iterator(get_arithmetic_array_iterator(n), function(factor, i) n[i] = get_implicit_cast(factor, n.value_type) end)

        else
            n.value_type = check_cast_expression(n)
        end
        
        return n.value_type
    end

    function get_max_integral_kind(iterator)
        local max_kind = nil
        local max_dominance = 0

        for node in iterator do
            local dominance = Type.INTEGRAL_TYPE_DOMINANCE[node.value_type.kind]
            if(dominance > max_dominance) then
                max_kind = node.value_type.kind
                max_dominance = dominance
                
                if(max_dominance == Type.INTEGRAL_TYPE_DOMINANCE[Type.KINDS["LONG"]]) then
                    break
                end
            end
        end

        return max_kind
    end

    function get_arithmetic_array_iterator(n, up_to)
        local idx = 1
        local up_to = up_to or #n
        return function()
            if(idx > up_to) then
                return nil
            end
            local result = n[idx]
            idx = idx + 2
            return result, idx - 2
        end
    end

    function check_cast_expression(n)
        if(node_check(n, "CAST_EXPRESSION")) then
            n.value_type = check_type_name(n.type_specifier)
            for i=1, n.pointer_level do
                n.value_type = pointer(n.value_type)
            end
            check_cast_expression(n.child)
            if((Type.AGGREGATE_TYPES[n.child.value_type.kind] and not n.value_type.kind == Type.KINDS["POINTER"]) or Type.AGGREGATE_TYPES[n.value_type.kind]) then
                Diagnostics.submit(Message.error("Attempted type cast between non-scalar types: " .. to_string_pretty(n.child.value_type) .. " and " .. to_string_pretty(n.value_type), n.pos))
            end
        else
            n.value_type = check_unary_expression(n)
        end
        return n.value_type
    end

    function check_type_specifier(n)
        if(node_check(n.kind, "STRUCT_OR_UNION_SPECIFIER")) then
            n.value_type = get_symbol(n.kind.id.id, symbol_table.tag).type
        else
            n.value_type = base(n.kind)
        end
        return n.value_type
    end

    function check_unary_expression(n)
        if(node_check(n, "UNARY_EXPRESSION")) then
            if(node_check(n.child, "TYPE_NAME")) then
                check_type_name(n.child)
            else
                check_unary_expression(n.child)
            end
            if(n.operator == "++" or n.operator == "--") then
                if(n.child.value_type.kind == Type.KINDS["INT"] or n.child.value_type.kind == Type.KINDS["POINTER"]) then
                    n.value_type = n.child.value_type
                else
                    Diagnostics.submit(Message.error("pre-increment/decrement is only valid for ints or pointers", n.child.pos))
                end
            elseif(n.operator == "SIZEOF") then
                n.value_type = base("INT")
            elseif(n.operator == "&") then
                if(Type.is_function_pointer(n.child.value_type)) then
                    n.value_type = n.child.value_type
                else
                    n.value_type = pointer(n.child.value_type)
                end
            elseif(n.operator == "*") then
                if(Type.is_function_pointer(n.child.value_type)) then
                    n.value_type = n.child.value_type
                else
                    if(n.child.value_type.kind == Type.KINDS["POINTER"] or n.child.value_type.kind == Type.KINDS["ARRAY"]) then
                        if(n.child.value_type.points_to.kind == Type.KINDS["VOID"]) then
                            Diagnostics.submit(Message.error("Cannot dereference a void pointer", n.child.pos))
                        else
                            n.value_type = n.child.value_type.points_to
                        end
                    else
                        Diagnostics.submit(Message.error("The dereference operator can only be performed on either a pointer or an array", n.child.pos))
                    end
                end
            elseif(n.operator == "!") then
                n.value_type = base("INT")
            elseif(n.operator == "~") then
                n.value_type = base("INT")
            elseif(n.operator == "-") then
                if(Type.INTEGRAL_TYPES[n.child.value_type.kind] or n.child.value_type.kind == Type.KINDS["POINTER"]) then
                    n.value_type = n.child.value_type
                else
                    Diagnostics.submit(Message.error("unary minus is only valid for integral types or pointers", n.child.pos))
                end
            elseif(n.operator == "+") then
                if(n.child.value_type.kind == Type.KINDS["INT"] or n.child.value_type.kind == Type.KINDS["POINTER"]) then
                    n.value_type = n.child.value_type
                else
                    Diagnostics.submit(Message.error("unary plus is only valid for ints or pointers", n.child.pos))
                end
            else
                Diagnostics.submit(Message.error("Invalid unary operator", n.pos))
            end
        else
            check_postfix_expression(n)
        end

        return n.value_type
    end

    function check_type_name(n)
        local base_type = check_type_specifier(n.type_specifier)
        n.value_type = build_abstract_declarator(n.declarator, base_type)
        return n.value_type
    end

    function build_abstract_declarator(n, base_type)
        for i=1, n.pointer_level do
            base_type = pointer(base_type)
        end
        if(n.direct_abstract_declarator) then
            base_type = build_direct_abstract_declarator(n.direct_abstract_declarator, base_type)
        end

        return base_type
    end
    function build_direct_abstract_declarator(n, base_type)
        if(n.parameter_list) then
            local param_list = build_parameter_list(n.parameter_list)
            base_type = func(base_type, param_list)
        end

        for i = #n, 1, -1 do
            local dim = tonumber(n[i].value)
            assert(type(dim) == "number", "Array dimension must be an int constant")
            base_type = array(dim, base_type)
        end

        if(n.declarator) then
            base_type = build_abstract_declarator(n.declarator, base_type)
        end

        return base_type
    end

    function check_postfix_expression(n)
        if(node_check(n, "POSTFIX_EXPRESSION")) then
            local primary_expression_type = check_primary_expression(n.primary_expression)
            n.value_types = {}
            n.value_types[0] = primary_expression_type
            for i, operation in ipairs(n) do
                if(operation.type == "[") then
                    if(n.value_types[i-1].kind == Type.KINDS["POINTER"] or n.value_types[i-1].kind == Type.KINDS["ARRAY"]) then
                        if(n.value_types[i-1].points_to.kind ~= Type.KINDS["VOID"]) then
                            local index_type = check_expression(operation.value)
                            if(can_coerce(index_type, base("INT"))) then
                                table.insert(n.value_types, n.value_types[i-1].points_to) -- use the previous type to generate a new type
                            else
                                Diagnostics.submit(Message.error("Array index must be an int", operation.value.pos))
                            end
                        else
                            Diagnostics.submit(Message.error("Cannot index a void pointer or array", operation.value.pos))
                        end
                    else
                        Diagnostics.submit(Message.error("Can only index a pointer or an array", operation.value.pos))
                    end
                elseif(operation.type == "(") then
                    n.value_types[i-1] = n.value_types[i-1].kind == Type.KINDS["POINTER"] and n.value_types[i-1].points_to or n.value_types[i-1]
                    -- over eagerly converts function pointer to function
                    if(n.value_types[i-1].kind == Type.KINDS["FUNCTION"]) then
                        
                        check_argument_list(operation, n.value_types[i-1].parameter_types) -- passes entire operation node to update the argument tree if a cast is needed
                        table.insert(n.value_types, n.value_types[i-1].return_type)
                    else
                        Diagnostics.submit(Message.error("Function call can only be performed on a function", operation.value.pos))
                    end
                elseif(operation.type == "++" or operation.type == "--") then
                    if(n.value_types[i-1].kind ~= Type.KINDS["INT"] and n.value_types[i-1].kind ~= Type.KINDS["POINTER"]) then
                        Diagnostics.submit(Message.error("Post-increment/decrement can only be performed on integers or pointers", operation.value.pos))
                    end
                    table.insert(n.value_types, n.value_types[i-1])
                elseif(operation.type == ".") then
                    if(n.value_types[i-1].kind ~= Type.KINDS["STRUCT"] and n.value_types[i-1].kind ~= Type.KINDS["UNION"]) then
                        Diagnostics.submit(Message.error("Can only perform the member access operation on a struct or union", operation.value.pos))
                    end
                    local member_type = n.value_types[i-1].members[operation.value.id].type
                    -- Not the right spot for pointer decay
                    -- if(member_type.kind == Type.KINDS["ARRAY"]) then
                    --     member_type = pointer(member_type.points_to)
                    -- end
                    table.insert(n.value_types, member_type)
                elseif(operation.type == "->") then
                    if(n.value_types[i-1].kind ~= Type.KINDS["POINTER"] or n.value_types[i-1].points_to.kind ~= Type.KINDS["STRUCT"] and n.value_types[i-1].points_to.kind ~= Type.KINDS["UNION"]) then
                        Diagnostics.submit(Message.error("Can only perform the arrow operation on a pointer to a struct or union", operation.value.pos))
                    end
                    table.insert(n.value_types, n.value_types[i-1].points_to.members[operation.value.id].type) -- might add array handling
                else
                    Diagnostics.submit(Message.error("Invalid postfix operation", operation.pos))
                end
            end
            -- shift value type array left so that value_types[i] is the type expected after the operation i has taken place
            --n.value_types[0] = nil
            n.value_type = n.value_types[#n.value_types]
        else
            check_primary_expression(n)
        end

        return n.value_type
    end

    function check_argument_list(arguments, parameter_types)
        if((parameter_types.is_variadic and #arguments.value < #parameter_types) or (not parameter_types.is_variadic and #arguments.value ~= #parameter_types)) then
            Diagnostics.submit(Message.error("Argument list length does not match the parameter list length", arguments.value.pos))
        end

        for i, argument in ipairs(arguments.value) do
            local argument_type = check_assignment_expression(argument)
            
            --decay(argument_type)
            if(not (parameter_types.is_variadic or can_coerce(argument_type, parameter_types[i]))) then
                print(to_string_pretty(argument_type) .. " " .. to_string_pretty(parameter_types[i]))
                Diagnostics.submit(Message.error("Argument type does not match parameter type", argument.pos))
                
            end
            if(i <= #parameter_types) then
                if(argument_type.kind == Type.KINDS["INT"] and parameter_types[i].kind == Type.KINDS["LONG"]) then
                    arguments.value[i] = get_implicit_cast(argument, base("LONG"))
                end
            end
        end
    end

    function check_primary_expression(n)
        if(node_check(n, "INT")) then
            n.value_type = base({is_signed=not n.is_unsigned, kind="INT"})
        elseif(node_check(n, "LONG")) then
            n.value_type = base({is_signed=true, kind="LONG"})
        elseif(node_check(n, "IDENTIFIER")) then
            n.handle = get_symbol(n.value, symbol_table.ordinary)
            if(n.handle == nil) then
                Diagnostics.submit(Message.error("Symbol '" .. n.value .. "' used before definition", n.pos))
            end
            if(n.handle.type.kind == Type.KINDS["ARRAY"]) then
                n.value_type = n.handle.type --pointer(n.handle.type.points_to)
            else
                n.value_type = n.handle.type
            end
            if(n.value_type.kind == Type.KINDS["FUNCTION"]) then
                if(n.handle.place and n.handle.place.is_standard_function) then
                    included_standard_functions[n.value] = true
                end
                n.value_type = pointer(n.value_type)
            end
        elseif(node_check(n, "STRING_LITERAL")) then
            n.value_type = array(#n.value + 1, base("CHAR"))
        elseif(node_check(n, "CHARACTER")) then
            n.value_type = base("CHAR")
            -- TODO:Finish the other primary expression types
        elseif(node_check(n, "EXPRESSION")) then
            n.value_type = check_expression(n)
        elseif(node_check(n, "INITIALIZER_LIST")) then
            n.value_type = check_initializer_list(n)
        else
            print(n.type)
            Diagnostics.submit(Message.error("Invalid primary expression", n.pos))
        end
        return n.value_type
    end

    function process_declarator(n, type)
        
    end



    function build_declarator(n, base_type)
        local type = base_type
        for i=1, n.pointer_level do
            type = pointer(type)
        end

        n.value_type = build_direct_declarator(n.direct_declarator, type)
        

        return n.value_type
    end

    function build_direct_declarator(n, type)
        for i=#n.dimensions, 1, -1 do
            if(n.dimensions[i] ~= -1) then
                check_ternary_expression(n.dimensions[i])
                local status = CE_Analyzer.get_status(n.dimensions[i])
                if(status == CE_Analyzer.status_types["ICE"]) then
                    type = array(CE_Analyzer.get_value(n.dimensions[i]), type)
                else
                    Diagnostics.submit(Message.error("Array dimensions must be an integer constant expression", n.dimensions[i].pos))
                end
            else
                type=array(-1, type)
            end
        end
        if(n.parameter_list) then
            type = func(type, build_parameter_list(n.parameter_list))
        end
        if(n.declarator) then
            type = build_declarator(n.declarator, type)
        end
        
        return type
    end

    function build_parameter_list(n)
        local parameter_types = {}
        parameter_types.is_variadic = n.is_variadic
        for _, child in ipairs(n) do
            if(child.declarator) then
                local base_type = nil
                if(node_check(child.type_specifier.kind, "STRUCT_OR_UNION_SPECIFIER")) then
                    base_type = get_symbol(child.type_specifier.kind.id.id, symbol_table.tag).type
                elseif(Type.BASE_KINDS[string.upper(child.type_specifier.kind[1])]) then
                    base_type = base(child.type_specifier.kind)
                else
                    base_type = get_symbol(child.type_specifier.kind[1], symbol_table.ordinary).type
                end
                table.insert(parameter_types, build_declarator(child.declarator, base_type))
                if(parameter_types[#parameter_types].kind == Type.KINDS["ARRAY"]) then
                    parameter_types[#parameter_types] = pointer(parameter_types[#parameter_types].points_to)
                end
            else
                -- prototype
                -- TODO: make it use abstract declarator in the parser module rather than just the type name
                if(not Type.BASE_KINDS[string.upper(child.type_specifier.kind[1])]) then
                    local param_type = get_symbol(child.type_specifier.kind[1], symbol_table.ordinary).type
                    table.insert(parameter_types, param_type)
                else
                    table.insert(parameter_types, base(child.type_specifier.kind))
                end
                
                -- print(Type.to_string_pretty(parameter_types[#parameter_types]))

            end
            child.value_type = parameter_types[#parameter_types]
        end

        return parameter_types
    end

    check_program(ast)
    return ast, included_standard_functions
end


return Type_Checker