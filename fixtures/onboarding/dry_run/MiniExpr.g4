lexer grammar MiniExpr;

// Keywords
LET : 'let' ;
PRINT : 'print' ;

// Literals
NUMBER : [0-9]+ ('.' [0-9]+)? ;
STRING : '\'' (~['\\\r\n] | '\\' .)* '\'' ;
IDENT : [a-zA-Z_] [a-zA-Z0-9_]* ;

// Operators and punctuation
PLUS : '+' ;
MINUS : '-' ;
EQ : '=' ;
LPAREN : '(' ;
RPAREN : ')' ;
SEMI : ';' ;

// Hidden tokens
LINE_COMMENT : '//' ~[\r\n]* -> skip ;
WS : [ \t\r\n]+ -> skip ;
