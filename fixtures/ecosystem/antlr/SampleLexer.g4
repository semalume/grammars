lexer grammar SampleLexer;

// Keywords
IF : 'if' ;
ELSE : 'else' ;
RETURN : 'return' ;

// Literals
NUMBER : [0-9]+ ('.' [0-9]+)? ;
STRING : '\'' (~['\\\r\n] | '\\' .)* '\'' ;
IDENTIFIER : [a-zA-Z_] [a-zA-Z0-9_]* ;

// Operators and punctuation
PLUS : '+' ;
LPAREN : '(' ;
RPAREN : ')' ;
LBRACE : '{' ;
RBRACE : '}' ;
SEMI : ';' ;

// Hidden tokens
LINE_COMMENT : '//' ~[\r\n]* -> skip ;
BLOCK_COMMENT : '/*' .*? '*/' -> channel(HIDDEN) ;
WS : [ \t\r\n]+ -> skip ;
